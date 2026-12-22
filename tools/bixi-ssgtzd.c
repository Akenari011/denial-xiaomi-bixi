/* SPDX-License-Identifier: MIT */
/*
 * bixi-ssgtzd v3: Minimal standalone QRTR (SSGSCA svc=85 + MINK_QRTR_LA_SERVICE
 * svc=5009) <-> QTEE (tzsc) bridge for Xiaomi MIX Flip 2 (bixi, SM8750).
 *
 * Verified from stock /vendor/bin/ssgtzd & live qrtr-lookup:
 *   - CAppLoader(3) op=2 loadEmbedded("tzsc") -> app_ctrl
 *   - app_ctrl op=2 (1 OO) -> tzsc_svc
 *   - tzsc_svc op=1 (1 IO) -> register callback user object (qcomtee META ABI)
 *   - tzsc_svc op=3 (1 IB) -> forward modem message to tzsc
 *   - Modem SSGSCA QRTR service_id=85 (0x55), version=1, instance=0
 *   - Stock ssgtzd publishes MINK_QRTR_LA_SERVICE: service=5009, ver=1, inst=1
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/qrtr.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#define TEE_DEV                         "/dev/tee0"
#define QCOMTEE_ROOT_OP_GET_CLIENT_ENV  1U
#define ICLIENTENV_OP_OPEN              0U
#define UID_APPLOADER_3                 3U
#define UID_APPCLIENT_124               124U
#define APPLOADER_OP_LOAD_EMBEDDED      2U
#define APPCTRL_OP_GET_APP_OBJECT       2U
#define TZSC_OP_REGISTER_CB             1U
#define TZSC_OP_SEND_MSG                3U
#define QCOMTEE_OP_RELEASE              0xffffU
#define SSGSCA_QMI_SERVICE_ID           85U
#define SSGSCA_QMI_MSG_SEND             0x0001U
#define MINK_QRTR_LA_SERVICE            5009U
#define MINK_QRTR_LA_VERSION            1U
#define MINK_QRTR_LA_INSTANCE           1U
#define SSGTZD_QMI_CSI_SERVICE          1059U /* 0x423 */
#define SSGTZD_QMI_CSI_VERSION          1U
#define SSGTZD_QMI_CSI_INSTANCE         0U
#define CB_USER_OBJ_ID                  0x1001ULL

#define TEE_IOC_MAGIC                   0xa4
#define TEE_OBJREF_NULL                 ((uint64_t)(-1))
#define TEE_PARAM_VALUE_OUTPUT          2ULL
#define TEE_PARAM_VALUE_INOUT           3ULL
#define TEE_PARAM_UBUF_INPUT            8ULL
#define TEE_PARAM_UBUF_OUTPUT           9ULL
#define TEE_PARAM_OBJREF_INPUT          11ULL
#define TEE_PARAM_OBJREF_OUTPUT         12ULL
#define TEE_PARAM_ATTR_META             0x100ULL
#define QCOMTEE_OBJREF_FLAG_USER        (1ULL << 1)

struct tee_ioctl_buf_data { uint64_t buf_ptr; uint64_t buf_len; };
struct tee_ioctl_param { uint64_t attr; uint64_t a; uint64_t b; uint64_t c; };
struct tee_ioctl_object_invoke_arg {
    uint64_t id; uint32_t op; uint32_t ret; uint32_t num_params; uint32_t pad;
    struct tee_ioctl_param params[];
};
struct tee_iocl_supp_recv_arg {
    uint32_t func; uint32_t num_params; struct tee_ioctl_param params[];
};
struct tee_iocl_supp_send_arg {
    uint32_t ret; uint32_t num_params; struct tee_ioctl_param params[];
};
#define TEE_IOC_SUPPL_RECV    _IOR(TEE_IOC_MAGIC, 6,  struct tee_ioctl_buf_data)
#define TEE_IOC_SUPPL_SEND    _IOR(TEE_IOC_MAGIC, 7,  struct tee_ioctl_buf_data)
#define TEE_IOC_OBJECT_INVOKE _IOR(TEE_IOC_MAGIC, 10, struct tee_ioctl_buf_data)

static volatile sig_atomic_t g_stop = 0;
static int g_tee_fd = -1;
static int g_qrtr_fd = -1;
static int g_la_fd = -1;
static int g_1059_fd = -1;
static struct sockaddr_qrtr g_ssgsca_addr;
static int g_have_ssgsca = 0;
static uint16_t g_txn = 1;
static pthread_mutex_t g_qrtr_lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t g_cb_buf[4096] __attribute__((aligned(8)));

static void on_sig(int sig) { (void)sig; g_stop = 1; }

static void dump_hex(const char *tag, const uint8_t *buf, size_t n)
{
    printf("%s len=%zu:", tag, n);
    for (size_t i = 0; i < (n < 48 ? n : 48); i++) printf(" %02x", buf[i]);
    printf("\n");
    fflush(stdout);
}

static int tee_invoke(int fd, uint64_t obj_id, uint32_t op,
                      struct tee_ioctl_param *params, uint32_t nparams, uint32_t *svc_ret)
{
    size_t sz = sizeof(struct tee_ioctl_object_invoke_arg) + nparams * sizeof(struct tee_ioctl_param);
    struct tee_ioctl_object_invoke_arg *arg = calloc(1, sz);
    if (!arg) return -ENOMEM;
    arg->id = obj_id; arg->op = op; arg->num_params = nparams;
    if (nparams && params) memcpy(arg->params, params, nparams * sizeof(*params));
    struct tee_ioctl_buf_data bd = { .buf_ptr = (uint64_t)(uintptr_t)arg, .buf_len = sz };
    int rc = ioctl(fd, TEE_IOC_OBJECT_INVOKE, &bd);
    if (rc < 0) { int e = -errno; free(arg); return e; }
    if (svc_ret) *svc_ret = arg->ret;
    if (nparams && params) memcpy(params, arg->params, nparams * sizeof(*params));
    free(arg);
    return 0;
}

static int qmi_send_ssgsca(const uint8_t *data, size_t len)
{
    if (!g_have_ssgsca || g_qrtr_fd < 0 || len > 1024) return -ENODEV;
    uint8_t pkt[7 + 3 + 4 + 1024];
    uint16_t txn, msg_len = (uint16_t)(3 + 4 + len), tlv_len = (uint16_t)(4 + len);
    pthread_mutex_lock(&g_qrtr_lock);
    txn = g_txn++;
    pkt[0] = 0x00;
    pkt[1] = (uint8_t)(txn & 0xff); pkt[2] = (uint8_t)(txn >> 8);
    pkt[3] = (uint8_t)(SSGSCA_QMI_MSG_SEND & 0xff); pkt[4] = (uint8_t)(SSGSCA_QMI_MSG_SEND >> 8);
    pkt[5] = (uint8_t)(msg_len & 0xff); pkt[6] = (uint8_t)(msg_len >> 8);
    pkt[7] = 0x01;
    pkt[8] = (uint8_t)(tlv_len & 0xff); pkt[9] = (uint8_t)(tlv_len >> 8);
    uint32_t dlen = (uint32_t)len;
    memcpy(pkt + 10, &dlen, 4);
    memcpy(pkt + 14, data, len);
    ssize_t n = sendto(g_qrtr_fd, pkt, 14 + len, 0,
                       (struct sockaddr *)&g_ssgsca_addr, sizeof(g_ssgsca_addr));
    pthread_mutex_unlock(&g_qrtr_lock);
    printf("bixi-ssgtzd: TX SSGSCA txn=%u len=%zu sent=%zd err=%d\n", txn, len, n, n < 0 ? errno : 0);
    fflush(stdout);
    return n < 0 ? -errno : 0;
}

static int publish_qrtr_service(uint32_t service, uint32_t version, uint32_t instance)
{
    int fd = socket(AF_QIPCRTR, SOCK_DGRAM, 0);
    if (fd < 0) return -errno;
    /* Read local nid first: af_qrtr bind() rejects sq_node != ipc->us.sq_node with EINVAL */
    struct sockaddr_qrtr local = {0};
    socklen_t llen = sizeof(local);
    if (getsockname(fd, (struct sockaddr *)&local, &llen) < 0) {
        int e = -errno; close(fd); return e;
    }
    local.sq_family = AF_QIPCRTR;
    local.sq_port = 0;
    if (bind(fd, (struct sockaddr *)&local, sizeof(local)) < 0) {
        int e = -errno; close(fd); return e;
    }
    llen = sizeof(local);
    if (getsockname(fd, (struct sockaddr *)&local, &llen) < 0) {
        int e = -errno; close(fd); return e;
    }
    struct sockaddr_qrtr ctrl = {
        .sq_family = AF_QIPCRTR,
        .sq_node = local.sq_node,
        .sq_port = QRTR_PORT_CTRL,
    };
    struct qrtr_ctrl_pkt pkt = {0};
    pkt.cmd = QRTR_TYPE_NEW_SERVER;
    pkt.server.service = service;
    pkt.server.instance = (instance << 8) | version;
    pkt.server.node = local.sq_node;
    pkt.server.port = local.sq_port;
    if (sendto(fd, &pkt, sizeof(pkt), 0, (struct sockaddr *)&ctrl, sizeof(ctrl)) < 0) {
        int e = -errno; close(fd); return e;
    }
    printf("published QRTR svc=%u ver=%u inst=%u at node=%u port=%u\n",
           service, version, instance, local.sq_node, local.sq_port);
    fflush(stdout);
    return fd;
}

static int lookup_ssgsca(struct sockaddr_qrtr *out)
{
    int lfd = socket(AF_QIPCRTR, SOCK_DGRAM, 0);
    if (lfd < 0) return -errno;
    struct sockaddr_qrtr local = {0};
    socklen_t llen = sizeof(local);
    if (getsockname(lfd, (struct sockaddr *)&local, &llen) < 0) {
        int e = -errno; close(lfd); return e;
    }
    struct sockaddr_qrtr ctrl = {
        .sq_family = AF_QIPCRTR,
        .sq_node = local.sq_node,
        .sq_port = QRTR_PORT_CTRL,
    };
    struct qrtr_ctrl_pkt req = {0};
    req.cmd = QRTR_TYPE_NEW_LOOKUP;
    req.server.service = SSGSCA_QMI_SERVICE_ID;
    req.server.instance = 0;
    if (sendto(lfd, &req, sizeof(req), 0, (struct sockaddr *)&ctrl, sizeof(ctrl)) < 0) {
        int e = -errno; close(lfd); return e;
    }
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(lfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    int found = -ENOENT;
    while (!g_stop) {
        struct qrtr_ctrl_pkt resp;
        struct sockaddr_qrtr from;
        socklen_t flen = sizeof(from);
        ssize_t n = recvfrom(lfd, &resp, sizeof(resp), 0, (struct sockaddr *)&from, &flen);
        if (n < 0) break;
        if (from.sq_port != QRTR_PORT_CTRL || n < 20) continue;
        if (resp.cmd == QRTR_TYPE_NEW_SERVER) {
            if (resp.server.service == 0 && resp.server.instance == 0) break;
            if (resp.server.service == SSGSCA_QMI_SERVICE_ID) {
                out->sq_family = AF_QIPCRTR;
                out->sq_node = resp.server.node;
                out->sq_port = resp.server.port;
                found = 0;
                break;
            }
        }
    }
    close(lfd);
    return found;
}

static void *suppl_thread(void *arg)
{
    (void)arg;
    const uint32_t maxp = 7;
    size_t rsz = sizeof(struct tee_iocl_supp_recv_arg) + maxp * sizeof(struct tee_ioctl_param);
    size_t ssz = sizeof(struct tee_iocl_supp_send_arg) + maxp * sizeof(struct tee_ioctl_param);
    struct tee_iocl_supp_recv_arg *rv = calloc(1, rsz);
    struct tee_iocl_supp_send_arg *sv = calloc(1, ssz);
    if (!rv || !sv) { free(rv); free(sv); return NULL; }
    printf("bixi-ssgtzd: supplicant callback thread started\n");
    fflush(stdout);
    while (!g_stop) {
        memset(rv, 0, rsz);
        rv->num_params = maxp;
        rv->params[0].attr = TEE_PARAM_VALUE_INOUT | TEE_PARAM_ATTR_META;
        rv->params[0].a = (uint64_t)(uintptr_t)g_cb_buf;
        rv->params[0].b = sizeof(g_cb_buf);
        struct tee_ioctl_buf_data rbd = { .buf_ptr = (uint64_t)(uintptr_t)rv, .buf_len = rsz };
        if (ioctl(g_tee_fd, TEE_IOC_SUPPL_RECV, &rbd) < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            printf("bixi-ssgtzd: SUPPL_RECV err=%d (%s)\n", errno, strerror(errno));
            fflush(stdout);
            break;
        }
        uint64_t obj_id = rv->params[0].a;
        uint64_t req_id = rv->params[0].b;
        uint32_t op = rv->func;
        uint32_t np = (rv->num_params > 1) ? (rv->num_params - 1) : 0;
        printf("bixi-ssgtzd: CB obj=0x%llx req=%llu op=0x%x np=%u\n",
               (unsigned long long)obj_id, (unsigned long long)req_id, op, np);
        if (op != QCOMTEE_OP_RELEASE) {
            for (uint32_t i = 1; i <= np && i < maxp; i++) {
                printf("  p[%u] attr=%llu a=0x%llx b=%llu\n", i,
                       (unsigned long long)rv->params[i].attr,
                       (unsigned long long)rv->params[i].a,
                       (unsigned long long)rv->params[i].b);
                if (rv->params[i].attr == TEE_PARAM_UBUF_INPUT && rv->params[i].b > 0 && rv->params[i].b <= 1024) {
                    const uint8_t *d = (const uint8_t *)(uintptr_t)rv->params[i].a;
                    dump_hex("  cb_in", d, (size_t)rv->params[i].b);
                    qmi_send_ssgsca(d, (size_t)rv->params[i].b);
                }
            }
        }
        fflush(stdout);
        memset(sv, 0, ssz);
        sv->ret = 0;
        sv->num_params = 1 + np;
        sv->params[0].attr = TEE_PARAM_VALUE_OUTPUT | TEE_PARAM_ATTR_META;
        sv->params[0].a = req_id;
        if (op != QCOMTEE_OP_RELEASE && np > 0) {
            for (uint32_t i = 1; i <= np && i < maxp; i++)
                sv->params[i] = rv->params[i];
        }
        struct tee_ioctl_buf_data sbd = { .buf_ptr = (uint64_t)(uintptr_t)sv, .buf_len = ssz };
        if (ioctl(g_tee_fd, TEE_IOC_SUPPL_SEND, &sbd) < 0) {
            printf("bixi-ssgtzd: SUPPL_SEND err=%d (%s)\n", errno, strerror(errno));
            fflush(stdout);
        }
    }
    free(rv); free(sv);
    return NULL;
}

int main(int argc, char **argv)
{
    int daemon_mode = (argc > 1 && strcmp(argv[1], "--daemon") == 0);
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    g_tee_fd = open(TEE_DEV, O_RDWR);
    if (g_tee_fd < 0) { printf("open %s: %s\n", TEE_DEV, strerror(errno)); return 1; }

    uint32_t uid = 1000; const char *name = "ssgtzd";
    uint8_t idbuf[32]; size_t alen = strlen(name);
    idbuf[0] = 0xa2; idbuf[1] = 1; idbuf[2] = 0x1a;
    idbuf[3] = uid >> 24; idbuf[4] = uid >> 16; idbuf[5] = uid >> 8; idbuf[6] = uid;
    idbuf[7] = 3; idbuf[8] = (uint8_t)(0x60 + alen); memcpy(idbuf + 9, name, alen);
    uint32_t svc = 0;
    struct tee_ioctl_param rp[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)idbuf, .b = 9 + alen },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    if (tee_invoke(g_tee_fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_GET_CLIENT_ENV, rp, 2, &svc) < 0 || svc != 0) {
        printf("getClientEnv failed svc=%u\n", svc); return 2;
    }
    uint64_t env_id = rp[1].a;

    uint64_t app_ctrl = TEE_OBJREF_NULL;
    uint32_t ldr_uid = UID_APPLOADER_3;
    struct tee_ioctl_param lo[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&ldr_uid, .b = 4 },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    if (tee_invoke(g_tee_fd, env_id, ICLIENTENV_OP_OPEN, lo, 2, &svc) == 0 && svc == 0) {
        const char *tz = "tzsc";
        struct tee_ioctl_param le[2] = {
            { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)tz, .b = 4 },
            { .attr = TEE_PARAM_OBJREF_OUTPUT },
        };
        int rc = tee_invoke(g_tee_fd, lo[1].a, APPLOADER_OP_LOAD_EMBEDDED, le, 2, &svc);
        printf("loadEmbedded(tzsc): rc=%d svc=%u(0x%x) ctrl=%llu\n", rc, svc, svc, (unsigned long long)le[1].a);
        if (rc == 0 && svc == 0) app_ctrl = le[1].a;
    }
    if (app_ctrl == TEE_OBJREF_NULL) {
        uint32_t ac_uid = UID_APPCLIENT_124;
        struct tee_ioctl_param aco[2] = {
            { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&ac_uid, .b = 4 },
            { .attr = TEE_PARAM_OBJREF_OUTPUT },
        };
        if (tee_invoke(g_tee_fd, env_id, ICLIENTENV_OP_OPEN, aco, 2, &svc) == 0 && svc == 0) {
            const char *tz = "tzsc";
            struct tee_ioctl_param ga[2] = {
                { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)tz, .b = 4 },
                { .attr = TEE_PARAM_OBJREF_OUTPUT },
            };
            int rc = tee_invoke(g_tee_fd, aco[1].a, 0, ga, 2, &svc);
            printf("AppClient.get(tzsc): rc=%d svc=%u(0x%x) ctrl=%llu\n", rc, svc, svc, (unsigned long long)ga[1].a);
            if (rc == 0 && svc == 0) app_ctrl = ga[1].a;
        }
    }
    if (app_ctrl == TEE_OBJREF_NULL) { printf("ERROR: no tzsc app_ctrl\n"); return 3; }

    struct tee_ioctl_param go[1] = { { .attr = TEE_PARAM_OBJREF_OUTPUT } };
    int rc = tee_invoke(g_tee_fd, app_ctrl, APPCTRL_OP_GET_APP_OBJECT, go, 1, &svc);
    printf("tzsc.getAppObject(op=2): rc=%d svc=%u(0x%x) tzsc_svc=%llu\n",
           rc, svc, svc, (unsigned long long)go[0].a);
    if (rc < 0 || svc != 0) return 4;
    uint64_t tzsc_svc = go[0].a;

    g_qrtr_fd = socket(AF_QIPCRTR, SOCK_DGRAM, 0);
    if (g_qrtr_fd < 0) { printf("socket(AF_QIPCRTR): %s\n", strerror(errno)); return 5; }
    if (lookup_ssgsca(&g_ssgsca_addr) == 0) {
        g_have_ssgsca = 1;
        printf("SSGSCA(85) found: node=%u port=%u\n", g_ssgsca_addr.sq_node, g_ssgsca_addr.sq_port);
    } else {
        printf("SSGSCA(85) NOT found yet\n");
    }
    fflush(stdout);

    /* Publish MINK_QRTR_LA_SERVICE (5009, v1, inst=1) so the modem can reach us */
    g_la_fd = publish_qrtr_service(MINK_QRTR_LA_SERVICE, MINK_QRTR_LA_VERSION, MINK_QRTR_LA_INSTANCE);
    if (g_la_fd < 0) {
        printf("publish 5009 failed: %d\n", g_la_fd);
        fflush(stdout);
    }
    /* Publish qmi_csi service 1059 (0x423, v1, inst=0) used by stock ssgtzd */
    g_1059_fd = publish_qrtr_service(SSGTZD_QMI_CSI_SERVICE, SSGTZD_QMI_CSI_VERSION, SSGTZD_QMI_CSI_INSTANCE);
    if (g_1059_fd < 0) {
        printf("publish 1059 failed: %d\n", g_1059_fd);
        fflush(stdout);
    }

    pthread_t th;
    pthread_create(&th, NULL, suppl_thread, NULL);
    usleep(50000);
    struct tee_ioctl_param rcb[1] = {
        { .attr = TEE_PARAM_OBJREF_INPUT, .a = CB_USER_OBJ_ID, .b = QCOMTEE_OBJREF_FLAG_USER },
    };
    svc = 0;
    rc = tee_invoke(g_tee_fd, tzsc_svc, TZSC_OP_REGISTER_CB, rcb, 1, &svc);
    printf("tzsc.registerCB(op=1): rc=%d svc=%u(0x%x)\n", rc, svc, svc);
    fflush(stdout);

    int rx_cnt = 0;
    for (int t = 0; (daemon_mode || t < 15) && !g_stop; t++) {
        struct pollfd pfds[3];
        const char *names[3];
        nfds_t nfds = 0;
        pfds[nfds].fd = g_qrtr_fd; pfds[nfds].events = POLLIN; names[nfds++] = "85";
        if (g_la_fd >= 0)   { pfds[nfds].fd = g_la_fd;   pfds[nfds].events = POLLIN; names[nfds++] = "5009"; }
        if (g_1059_fd >= 0) { pfds[nfds].fd = g_1059_fd; pfds[nfds].events = POLLIN; names[nfds++] = "1059"; }
        int pr = poll(pfds, nfds, 1000);
        if (pr <= 0) continue;
        for (nfds_t idx = 0; idx < nfds; idx++) {
            if (!(pfds[idx].revents & POLLIN)) continue;
            uint8_t buf[2048];
            struct sockaddr_qrtr from;
            socklen_t flen = sizeof(from);
            ssize_t n = recvfrom(pfds[idx].fd, buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
            if (n <= 0) continue;
            /* Ignore QRTR_PORT_CTRL (DEL_CLIENT etc.) noise from local clients */
            if (from.sq_port == QRTR_PORT_CTRL) continue;
            rx_cnt++;
            char tag[64];
            snprintf(tag, sizeof(tag), "RX[%s] node=%u port=%u",
                     names[idx], from.sq_node, from.sq_port);
            dump_hex(tag, buf, (size_t)n);
            if (idx == 0 && n >= 14 && buf[0] == 0x04 && buf[7] == 0x01) {
                uint32_t dlen = 0;
                memcpy(&dlen, buf + 10, 4);
                if (dlen > 0 && 14 + dlen <= (size_t)n) {
                    struct tee_ioctl_param tp[1] = {
                        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)(buf + 14), .b = dlen },
                    };
                    uint32_t tsvc = 0;
                    int trc = tee_invoke(g_tee_fd, tzsc_svc, TZSC_OP_SEND_MSG, tp, 1, &tsvc);
                    printf("tzsc.sendMsg(op=3, %uB): rc=%d svc=%u(0x%x)\n", dlen, trc, tsvc, tsvc);
                    fflush(stdout);
                }
            }
        }
    }
    printf("bixi-ssgtzd: done (rx_cnt=%d)\n", rx_cnt);
    g_stop = 1;
    if (g_1059_fd >= 0) close(g_1059_fd);
    if (g_la_fd >= 0) close(g_la_fd);
    close(g_qrtr_fd);
    close(g_tee_fd);
    return 0;
}
