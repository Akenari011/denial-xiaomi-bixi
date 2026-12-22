/* SPDX-License-Identifier: MIT */
/*
 * bixi-pfm-probe-v6: Call CAppLoader(3) op=2 (loadEmbedded) for 'tzsc' and
 * 'qwes' (matching ssgtzd 0x10c6c), then probe IPFM(119) op=5 and op=0.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#define TEE_DEV                         "/dev/tee0"
#define DEFAULT_LIC                     "/var/lib/bixi-pfm/licenses/2024-07-05_platform_RSA_SM8750_license_ef9a4965-9aed-480f-ab94-5e8c556e03b2.pfm.inst"
#define QCOMTEE_ROOT_OP_GET_CLIENT_ENV  1U
#define ICLIENTENV_OP_OPEN              0U
#define UID_APPLOADER_3                 3U
#define UID_IPFM_119                    119U
#define APPLOADER_OP_LOAD_EMBEDDED      2U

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

static int load_emb(int fd, uint64_t loader_id, const char *name)
{
    uint32_t svc = 0;
    struct tee_ioctl_param p[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)name, .b = strlen(name) },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    int rc = tee_invoke(fd, loader_id, APPLOADER_OP_LOAD_EMBEDDED, p, 2, &svc);
    printf("loadEmbedded(%s): rc=%d svc=%u(0x%x) obj=%llu\n", name, rc, svc, svc, (unsigned long long)p[1].a);
    return (rc == 0 && svc == 0) ? 0 : -1;
}

static int read_file(const char *path, uint8_t **out_buf, size_t *out_len)
{
    struct stat st;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -errno;
    if (fstat(fd, &st) < 0 || st.st_size <= 0 || st.st_size > 262144) { close(fd); return -EINVAL; }
    uint8_t *buf = malloc((size_t)st.st_size);
    if (!buf) { close(fd); return -ENOMEM; }
    size_t got = 0;
    while (got < (size_t)st.st_size) {
        ssize_t n = read(fd, buf + got, (size_t)st.st_size - got);
        if (n <= 0) { free(buf); close(fd); return -EIO; }
        got += (size_t)n;
    }
    close(fd); *out_buf = buf; *out_len = got;
    return 0;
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
    uint64_t ldr = 0;
    if (open_svc(fd, env_id, UID_APPLOADER_3, &ldr) == 0) {
        load_emb(fd, ldr, "qwes");
        load_emb(fd, ldr, "tzsc");
    }
    uint64_t pfm_id = 0;
    if (open_svc(fd, env_id, UID_IPFM_119, &pfm_id) == 0) {
        uint8_t fbuf[512] = {0};
        struct tee_ioctl_param p5[1] = {
            { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)fbuf, .b = sizeof(fbuf) },
        };
        svc = 0;
        int rc = tee_invoke(fd, pfm_id, 5, p5, 1, &svc);
        printf("IPFM op=5: rc=%d svc=%u(0x%x) len=%llu\n", rc, svc, svc, (unsigned long long)p5[0].b);
        if (rc == 0 && svc == 0 && p5[0].b > 0) {
            printf("hex:");
            size_t n = p5[0].b < 32 ? p5[0].b : 32;
            for (size_t i = 0; i < n; i++) printf(" %02x", fbuf[i]);
            printf("\n");
        }
        uint8_t *lic = NULL; size_t lic_len = 0;
        if (read_file(DEFAULT_LIC, &lic, &lic_len) == 0) {
            uint8_t serial[256] = {0}; char err_str[1025] = {0}; uint64_t flags = 0;
            struct tee_ioctl_param ip[4] = {
                { .attr = TEE_PARAM_UBUF_INPUT,  .a = (uint64_t)(uintptr_t)lic,     .b = lic_len },
                { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)serial,  .b = 256 },
                { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)err_str, .b = 1024 },
                { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)&flags,  .b = 8 },
            };
            svc = 0;
            rc = tee_invoke(fd, pfm_id, 0, ip, 4, &svc);
            printf("IPFM op=0: rc=%d svc=%u(0x%x) err='%.*s'\n", rc, svc, svc, (int)(ip[2].b < 160 ? ip[2].b : 160), err_str);
            free(lic);
        }
    }
    close(fd);
    return 0;
}
