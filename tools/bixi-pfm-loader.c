/* SPDX-License-Identifier: MIT */
/*
 * bixi-pfm-loader: Minimal standalone Qualcomm QTEE IPFM license loader
 * using the mainline Linux qcomtee /dev/tee0 SMC Invoke ioctl ABI.
 *
 * Reverse-verified from Xiaomi MIX Flip 2 (bixi, SM8750) vendor binaries:
 *   - IClientEnv_open(env, CPFM_UID=119 [0x77], &pfm_obj)  [op=0, 1 IB + 1 OO]
 *   - IPFM_InstallLicense(pfm_obj, lic, len, serial[32], err[128], flags[8])
 *       [op=0, ObjectCounts=0x31 => 1 IB + 3 OB]
 */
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
#define CPFM_UID                        119U /* 0x77 */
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

struct tee_ioctl_buf_data {
    uint64_t buf_ptr;
    uint64_t buf_len;
};

struct tee_ioctl_param {
    uint64_t attr;
    uint64_t a;
    uint64_t b;
    uint64_t c;
};

struct tee_ioctl_object_invoke_arg {
    uint64_t id;
    uint32_t op;
    uint32_t ret;
    uint32_t num_params;
    uint32_t pad;
    struct tee_ioctl_param params[];
};

#define TEE_IOC_OBJECT_INVOKE _IOR(TEE_IOC_MAGIC, 10, struct tee_ioctl_buf_data)

static int tee_invoke(int fd, uint64_t obj_id, uint32_t op,
                      struct tee_ioctl_param *params, uint32_t nparams,
                      uint32_t *svc_ret)
{
    size_t sz = sizeof(struct tee_ioctl_object_invoke_arg) +
                nparams * sizeof(struct tee_ioctl_param);
    struct tee_ioctl_object_invoke_arg *arg = calloc(1, sz);
    if (!arg) return -ENOMEM;
    arg->id = obj_id;
    arg->op = op;
    arg->num_params = nparams;
    if (nparams && params)
        memcpy(arg->params, params, nparams * sizeof(*params));

    struct tee_ioctl_buf_data bd = {
        .buf_ptr = (uint64_t)(uintptr_t)arg,
        .buf_len = sz,
    };
    int rc = ioctl(fd, TEE_IOC_OBJECT_INVOKE, &bd);
    if (rc < 0) {
        int e = -errno;
        free(arg);
        return e;
    }
    if (svc_ret) *svc_ret = arg->ret;
    if (nparams && params)
        memcpy(params, arg->params, nparams * sizeof(*params));
    free(arg);
    return 0;
}

static int open_client_env(int fd, uint64_t *env_id)
{
    uint32_t uid = geteuid();
    uint8_t identity[] = {
        0xa2, 1, 0x1a,
        (uint8_t)(uid >> 24), (uint8_t)(uid >> 16),
        (uint8_t)(uid >> 8), (uint8_t)uid,
        3, 0x6f,
        'b','i','x','i','-','p','f','m','-','l','o','a','d','e','r'
    };
    uint32_t svc = 0;
    struct tee_ioctl_param p1[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)identity, .b = sizeof(identity) },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    int rc = tee_invoke(fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_GET_CLIENT_ENV, p1, 2, &svc);
    if (rc == 0 && svc == 0) {
        *env_id = p1[1].a;
        fprintf(stderr, "bixi-pfm-loader: got ClientEnv via op=1 id=%llu\n",
                (unsigned long long)*env_id);
        return 0;
    }
    fprintf(stderr, "bixi-pfm-loader: root op=1 rc=%d svc=%u; trying op=5 (REG_WITH_CREDENTIALS)\n", rc, svc);

    struct tee_ioctl_param p5[2] = {
        { .attr = TEE_PARAM_OBJREF_INPUT, .a = TEE_OBJREF_NULL, .b = 0 },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    svc = 0;
    rc = tee_invoke(fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_REG_WITH_CREDS, p5, 2, &svc);
    if (rc == 0 && svc == 0) {
        *env_id = p5[1].a;
        fprintf(stderr, "bixi-pfm-loader: got ClientEnv via op=5 id=%llu\n",
                (unsigned long long)*env_id);
        return 0;
    }
    fprintf(stderr, "bixi-pfm-loader: root op=5 failed rc=%d svc=%u\n", rc, svc);
    return rc ? rc : -EACCES;
}

static int read_file(const char *path, uint8_t **out_buf, size_t *out_len)
{
    struct stat st;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -errno;
    if (fstat(fd, &st) < 0 || st.st_size <= 0 || st.st_size > 262144) {
        close(fd);
        return -EINVAL;
    }
    uint8_t *buf = malloc((size_t)st.st_size);
    if (!buf) { close(fd); return -ENOMEM; }
    size_t got = 0;
    while (got < (size_t)st.st_size) {
        ssize_t n = read(fd, buf + got, (size_t)st.st_size - got);
        if (n <= 0) { free(buf); close(fd); return -EIO; }
        got += (size_t)n;
    }
    close(fd);
    *out_buf = buf;
    *out_len = got;
    return 0;
}

static int has_suffix(const char *s, const char *suf)
{
    size_t ls = strlen(s), lf = strlen(suf);
    return ls >= lf && strcmp(s + ls - lf, suf) == 0;
}

int main(int argc, char **argv)
{
    const char *dir = (argc > 1) ? argv[1] : DEFAULT_LIC_DIR;
    int fd = open(TEE_DEV, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "bixi-pfm-loader: open(%s) failed: %s\n", TEE_DEV, strerror(errno));
        return 1;
    }

    uint64_t env_id = TEE_OBJREF_NULL;
    if (open_client_env(fd, &env_id) < 0) {
        close(fd);
        return 2;
    }

    uint32_t pfm_uid = CPFM_UID;
    uint32_t svc = 0;
    struct tee_ioctl_param open_p[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&pfm_uid, .b = sizeof(pfm_uid) },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    int rc = tee_invoke(fd, env_id, ICLIENTENV_OP_OPEN, open_p, 2, &svc);
    if (rc < 0 || svc != 0) {
        fprintf(stderr, "bixi-pfm-loader: IClientEnv_open(%u) failed: rc=%d svc=%u (0x%x)\n",
                pfm_uid, rc, svc, svc);
        close(fd);
        return 3;
    }
    uint64_t pfm_id = open_p[1].a;
    fprintf(stderr, "bixi-pfm-loader: opened IPFM (uid=%u) obj_id=%llu\n",
            pfm_uid, (unsigned long long)pfm_id);

    DIR *d = opendir(dir);
    if (!d) {
        fprintf(stderr, "bixi-pfm-loader: opendir(%s) failed: %s\n", dir, strerror(errno));
        close(fd);
        return 4;
    }

    int total = 0, ok = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (!has_suffix(de->d_name, ".pfm.inst")) continue;
        char path[512];
        snprintf(path, sizeof(path), "%s/%s", dir, de->d_name);
        uint8_t *buf = NULL; size_t len = 0;
        if (read_file(path, &buf, &len) < 0) {
            fprintf(stderr, "bixi-pfm-loader: read failed: %s\n", path);
            continue;
        }
        total++;
        uint8_t serial[32] = {0};
        char err_str[129] = {0};
        uint64_t flags = 0;
        struct tee_ioctl_param inst_p[4] = {
            { .attr = TEE_PARAM_UBUF_INPUT,  .a = (uint64_t)(uintptr_t)buf,     .b = len },
            { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)serial,  .b = 32 },
            { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)err_str, .b = 128 },
            { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)&flags,  .b = 8 },
        };
        svc = 0;
        rc = tee_invoke(fd, pfm_id, IPFM_OP_INSTALL_LICENSE, inst_p, 4, &svc);
        if (rc == 0 && svc == 0) {
            ok++;
            fprintf(stderr, "bixi-pfm-loader: OK %s (len=%zu flags=0x%llx)\n",
                    de->d_name, len, (unsigned long long)flags);
        } else {
            err_str[128] = '\0';
            fprintf(stderr, "bixi-pfm-loader: FAIL %s rc=%d svc=%u (0x%x) err='%.*s'\n",
                    de->d_name, rc, svc, svc, (int)inst_p[2].b, err_str);
        }
        free(buf);
    }
    closedir(d);
    close(fd);
    fprintf(stderr, "bixi-pfm-loader: done %d/%d installed\n", ok, total);
    return (total > 0 && ok == total) ? 0 : 5;
}
