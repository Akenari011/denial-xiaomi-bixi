/* SPDX-License-Identifier: MIT */
/*
 * bixi-pfm-probe-v5: Open QTEE embedded CAppLoader(3) and CAppClient(124)
 * on mainline qcomtee /dev/tee0 to probe embedded 'tzsc' and 'qwes' TAs,
 * and probe IPFM(119) op=0/op=5 after opening them.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define TEE_DEV                         "/dev/tee0"
#define QCOMTEE_ROOT_OP_GET_CLIENT_ENV  1U
#define ICLIENTENV_OP_OPEN              0U
#define UID_APPLOADER_3                 3U
#define UID_APPCLIENT_124               124U
#define UID_IPFM_119                    119U

#define TEE_IOC_MAGIC                   0xa4
#define TEE_OBJREF_NULL                 ((uint64_t)(-1))
#define TEE_PARAM_UBUF_INPUT            8ULL
#define TEE_PARAM_UBUF_OUTPUT           9ULL
#define TEE_PARAM_OBJREF_OUTPUT         12ULL

struct tee_ioctl_buf_data { uint64_t buf_ptr; uint64_t buf_len; };
struct tee_ioctl_param { uint64_t attr; uint64_t a; uint64_t b; uint64_t c; };
struct tee_ioctl_object_invoke_arg {
    uint64_t id; uint32_t op; uint32_t ret; uint32_t num_params; uint32_t pad;
    struct tee_ioctl_param params[];
};
#define TEE_IOC_OBJECT_INVOKE _IOR(TEE_IOC_MAGIC, 10, struct tee_ioctl_buf_data)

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

static int open_svc(int fd, uint64_t env_id, uint32_t uid, uint64_t *out_id)
{
    uint32_t svc = 0;
    struct tee_ioctl_param p[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&uid, .b = 4 },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    int rc = tee_invoke(fd, env_id, ICLIENTENV_OP_OPEN, p, 2, &svc);
    printf("open(uid=%u): rc=%d svc=%u(0x%x) obj=%llu\n", uid, rc, svc, svc, (unsigned long long)p[1].a);
    if (rc == 0 && svc == 0) { *out_id = p[1].a; return 0; }
    return -1;
}

static int appclient_get(int fd, uint64_t ac_id, const char *name, uint64_t *out_id)
{
    uint32_t svc = 0;
    struct tee_ioctl_param p[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)name, .b = strlen(name) },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    int rc = tee_invoke(fd, ac_id, 0, p, 2, &svc);
    printf("AppClient.get(%s): rc=%d svc=%u(0x%x) obj=%llu\n", name, rc, svc, svc, (unsigned long long)p[1].a);
    if (rc == 0 && svc == 0) { *out_id = p[1].a; return 0; }
    return -1;
}

int main(void)
{
    int fd = open(TEE_DEV, O_RDWR);
    if (fd < 0) { printf("open %s: %s\n", TEE_DEV, strerror(errno)); return 1; }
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
    if (tee_invoke(fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_GET_CLIENT_ENV, rp, 2, &svc) < 0 || svc != 0) {
        printf("getClientEnv failed svc=%u\n", svc); close(fd); return 2;
    }
    uint64_t env_id = rp[1].a;
    uint64_t tmp = 0;
    open_svc(fd, env_id, UID_APPLOADER_3, &tmp);
    uint64_t ac_id = 0;
    if (open_svc(fd, env_id, UID_APPCLIENT_124, &ac_id) == 0) {
        appclient_get(fd, ac_id, "tzsc", &tmp);
        appclient_get(fd, ac_id, "qwes", &tmp);
        appclient_get(fd, ac_id, "featenabler", &tmp);
    }
    uint64_t pfm_id = 0;
    if (open_svc(fd, env_id, UID_IPFM_119, &pfm_id) == 0) {
        uint8_t fbuf[256] = {0};
        struct tee_ioctl_param p5[1] = {
            { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)fbuf, .b = sizeof(fbuf) },
        };
        svc = 0;
        int rc = tee_invoke(fd, pfm_id, 5, p5, 1, &svc);
        printf("IPFM op=5 (as ssgtzd): rc=%d svc=%u(0x%x) len=%llu\n", rc, svc, svc, (unsigned long long)p5[0].b);
    }
    close(fd);
    return 0;
}
