/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include <dirent.h>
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
#define DEFAULT_LIC_DIR                 "/var/lib/bixi-pfm/licenses"
#define CPFM_UID                        119U
#define IPFM_OP_INSTALL_LICENSE         0U
#define ICLIENTENV_OP_OPEN              0U
#define QCOMTEE_ROOT_OP_REG_WITH_CREDS  5U
#define QCOMTEE_ROOT_OP_GET_CLIENT_ENV  1U

#define TEE_IOC_MAGIC                   0xa4
#define TEE_OBJREF_NULL                 ((uint64_t)(-1))
#define TEE_PARAM_UBUF_INPUT            8ULL
#define TEE_PARAM_UBUF_OUTPUT           9ULL
#define TEE_PARAM_OBJREF_INPUT          11ULL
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

static int try_mode(const char *label, uint32_t uid, const char *appname, int use_op5,
                    const uint8_t *lic, size_t lic_len)
{
    int fd = open(TEE_DEV, O_RDWR);
    if (fd < 0) { printf("%s: open failed %d\n", label, errno); return -1; }
    uint64_t env_id = TEE_OBJREF_NULL;
    uint32_t svc = 0;
    int rc;
    if (!use_op5) {
        uint8_t idbuf[64];
        size_t alen = strlen(appname);
        idbuf[0] = 0xa2; idbuf[1] = 1; idbuf[2] = 0x1a;
        idbuf[3] = uid >> 24; idbuf[4] = uid >> 16; idbuf[5] = uid >> 8; idbuf[6] = uid;
        idbuf[7] = 3; idbuf[8] = (uint8_t)(0x60 + alen);
        memcpy(idbuf + 9, appname, alen);
        struct tee_ioctl_param p[2] = {
            { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)idbuf, .b = 9 + alen },
            { .attr = TEE_PARAM_OBJREF_OUTPUT },
        };
        rc = tee_invoke(fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_GET_CLIENT_ENV, p, 2, &svc);
        env_id = p[1].a;
    } else {
        struct tee_ioctl_param p[2] = {
            { .attr = TEE_PARAM_OBJREF_INPUT, .a = TEE_OBJREF_NULL, .b = 0 },
            { .attr = TEE_PARAM_OBJREF_OUTPUT },
        };
        rc = tee_invoke(fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_REG_WITH_CREDS, p, 2, &svc);
        env_id = p[1].a;
    }
    if (rc < 0 || svc != 0) {
        printf("%s: getEnv rc=%d svc=%u\n", label, rc, svc);
        close(fd); return -2;
    }
    uint32_t pfm_uid = CPFM_UID;
    struct tee_ioctl_param op[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&pfm_uid, .b = 4 },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    rc = tee_invoke(fd, env_id, ICLIENTENV_OP_OPEN, op, 2, &svc);
    if (rc < 0 || svc != 0) {
        printf("%s: open(119) rc=%d svc=%u\n", label, rc, svc);
        close(fd); return -3;
    }
    uint64_t pfm_id = op[1].a;
    uint8_t serial[32] = {0};
    char err_str[129] = {0};
    uint64_t flags = 0;
    struct tee_ioctl_param ip[4] = {
        { .attr = TEE_PARAM_UBUF_INPUT,  .a = (uint64_t)(uintptr_t)lic,     .b = lic_len },
        { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)serial,  .b = 32 },
        { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)err_str, .b = 128 },
        { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)&flags,  .b = 8 },
    };
    svc = 0;
    rc = tee_invoke(fd, pfm_id, IPFM_OP_INSTALL_LICENSE, ip, 4, &svc);
    printf("%s: rc=%d svc=%u(0x%x) s_len=%llu e_len=%llu f_len=%llu err='%.*s'\n",
           label, rc, svc, svc, (unsigned long long)ip[1].b, (unsigned long long)ip[2].b,
           (unsigned long long)ip[3].b, (int)(ip[2].b < 128 ? ip[2].b : 128), err_str);
    /* Also try op=0 with featenabler-style check: no extra probe if ok */
    close(fd);
    return (rc == 0 && svc == 0) ? 0 : 1;
}

int main(int argc, char **argv)
{
    const char *path = (argc > 1) ? argv[1] :
        DEFAULT_LIC_DIR "/2024-07-05_platform_RSA_SM8750_license_ef9a4965-9aed-480f-ab94-5e8c556e03b2.pfm.inst";
    uint8_t *lic = NULL; size_t lic_len = 0;
    if (read_file(path, &lic, &lic_len) < 0) {
        printf("read_file failed: %s\n", path);
        return 1;
    }
    printf("Testing %s (%zu bytes, last byte=0x%02x)\n", path, lic_len, lic[lic_len - 1]);
    try_mode("uid0+raw",      0,    "bixi-pfm-loader", 0, lic, lic_len);
    try_mode("uid1000+qwesd", 1000, "qwesd",           0, lic, lic_len);
    try_mode("op5+raw",       0,    "",                1, lic, lic_len);
    /* Try without trailing newline if present */
    size_t trim = lic_len;
    while (trim > 0 && (lic[trim-1]=='\n'||lic[trim-1]=='\r'||lic[trim-1]==' ')) trim--;
    if (trim != lic_len) {
        printf("Trimmed len=%zu\n", trim);
        try_mode("uid1000+trim", 1000, "qwesd", 0, lic, trim);
    }
    free(lic);
    return 0;
}
