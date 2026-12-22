/* SPDX-License-Identifier: MIT */
/*
 * bixi-pfm-probe-v2: Load stock featenabler TA via IQSEEComCompatAppLoader
 * (uid=122) on mainline qcomtee /dev/tee0, then invoke IPFM_InstallLicense
 * (uid=119, op=0) with the Smart Transmit .pfm.inst license.
 */
#define _GNU_SOURCE
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define TEE_DEV                         "/dev/tee0"
#define DEFAULT_TA_BASE                 "/run/stock-firmware/modem/image/featenabler"
#define DEFAULT_LIC                     "/var/lib/bixi-pfm/licenses/2024-07-05_platform_RSA_SM8750_license_ef9a4965-9aed-480f-ab94-5e8c556e03b2.pfm.inst"
#define CPFM_UID                        119U
#define CLOADER_UID                     122U
#define ICLIENTENV_OP_OPEN              0U
#define QCOMTEE_ROOT_OP_GET_CLIENT_ENV  1U
#define IPFM_OP_INSTALL_LICENSE         0U

#define TEE_IOC_MAGIC                   0xa4
#define TEE_OBJREF_NULL                 ((uint64_t)(-1))
#define TEE_PARAM_UBUF_INPUT            8ULL
#define TEE_PARAM_UBUF_OUTPUT           9ULL
#define TEE_PARAM_OBJREF_INPUT          11ULL
#define TEE_PARAM_OBJREF_OUTPUT         12ULL
#define QCOMTEE_OBJREF_FLAG_TEE         (1ULL << 0)
#define QCOMTEE_OBJREF_FLAG_MEM         (1ULL << 2)

struct tee_ioctl_shm_alloc_data { uint64_t size; uint32_t flags; int32_t id; };
#define TEE_IOC_SHM_ALLOC _IOWR(TEE_IOC_MAGIC, 1, struct tee_ioctl_shm_alloc_data)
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
    if (fstat(fd, &st) < 0 || st.st_size < 0 || st.st_size > 16*1024*1024) { close(fd); return -EINVAL; }
    size_t len = (size_t)st.st_size;
    uint8_t *buf = malloc(len ? len : 1);
    if (!buf) { close(fd); return -ENOMEM; }
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n <= 0) { free(buf); close(fd); return -EIO; }
        got += (size_t)n;
    }
    close(fd); *out_buf = buf; *out_len = got;
    return 0;
}

static int assemble_split_elf(const char *base, uint8_t **out_buf, size_t *out_len)
{
    char p[512];
    snprintf(p, sizeof(p), "%s.mdt", base);
    uint8_t *mdt = NULL; size_t mdt_len = 0;
    if (read_file(p, &mdt, &mdt_len) < 0) {
        printf("missing %s\n", p);
        return -ENOENT;
    }
    if (mdt_len < sizeof(Elf64_Ehdr) || memcmp(mdt, "\177ELF\002\001", 6)) {
        printf("bad ELF64 header in %s\n", p);
        free(mdt); return -EINVAL;
    }
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)mdt;
    const Elf64_Phdr *ph = (const Elf64_Phdr *)(mdt + eh->e_phoff);
    size_t total = mdt_len;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_offset + ph[i].p_filesz > total)
            total = ph[i].p_offset + ph[i].p_filesz;
    }
    uint8_t *elf = calloc(1, total);
    if (!elf) { free(mdt); return -ENOMEM; }
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_filesz == 0) continue;
        snprintf(p, sizeof(p), "%s.b%02d", base, i);
        uint8_t *seg = NULL; size_t slen = 0;
        if (read_file(p, &seg, &slen) == 0) {
            size_t c = slen < ph[i].p_filesz ? slen : ph[i].p_filesz;
            memcpy(elf + ph[i].p_offset, seg, c);
            free(seg);
        }
    }
    /* Copy ELF header + phdrs from mdt */
    size_t hdr_sz = eh->e_phoff + (size_t)eh->e_phnum * eh->e_phentsize;
    if (hdr_sz <= total) memcpy(elf, mdt, hdr_sz);
    free(mdt);
    *out_buf = elf; *out_len = total;
    return 0;
}

static int try_load_ta(int tee_fd, uint64_t env_id, const char *ta_base, const char *ta_name, uint64_t *app_id)
{
    uint8_t *elf = NULL; size_t elf_len = 0;
    if (assemble_split_elf(ta_base, &elf, &elf_len) < 0) return -1;
    printf("assembled %s ELF: %zu bytes\n", ta_name, elf_len);

    uint32_t loader_uid = CLOADER_UID, svc = 0;
    struct tee_ioctl_param op[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&loader_uid, .b = 4 },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    int rc = tee_invoke(tee_fd, env_id, ICLIENTENV_OP_OPEN, op, 2, &svc);
    if (rc < 0 || svc != 0) {
        printf("open(loader=122) rc=%d svc=%u\n", rc, svc);
        free(elf); return -2;
    }
    uint64_t loader_id = op[1].a;

    struct tee_ioctl_shm_alloc_data sd = { .size = elf_len, .flags = 0 };
    int shm_fd = ioctl(tee_fd, TEE_IOC_SHM_ALLOC, &sd);
    if (shm_fd < 0) {
        printf("TEE_IOC_SHM_ALLOC(%zu) failed: %s\n", elf_len, strerror(errno));
        free(elf); return -3;
    }
    void *map = mmap(NULL, sd.size, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
    if (map == MAP_FAILED) {
        printf("mmap failed: %s\n", strerror(errno));
        close(shm_fd); free(elf); return -4;
    }
    memcpy(map, elf, elf_len);
    free(elf);

    struct tee_ioctl_param lp[3] = {
        { .attr = TEE_PARAM_UBUF_INPUT,   .a = (uint64_t)(uintptr_t)ta_name, .b = strlen(ta_name) },
        { .attr = TEE_PARAM_OBJREF_INPUT, .a = (uint64_t)sd.id, .b = QCOMTEE_OBJREF_FLAG_MEM },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    svc = 0;
    rc = tee_invoke(tee_fd, loader_id, 0, lp, 3, &svc);
    printf("load(%s): rc=%d svc=%u(0x%x) app_id=%llu\n", ta_name, rc, svc, svc, (unsigned long long)lp[2].a);
    if (rc == 0 && svc == 0 && app_id) *app_id = lp[2].a;
    munmap(map, sd.size);
    close(shm_fd);
    return (rc == 0 && svc == 0) ? 0 : -5;
}

int main(int argc, char **argv)
{
    const char *ta_base = (argc > 1) ? argv[1] : DEFAULT_TA_BASE;
    const char *lic_path = (argc > 2) ? argv[2] : DEFAULT_LIC;

    int fd = open(TEE_DEV, O_RDWR);
    if (fd < 0) { printf("open %s: %s\n", TEE_DEV, strerror(errno)); return 1; }

    uint32_t uid = 1000;
    const char *name = "qwesd";
    uint8_t idbuf[32];
    size_t alen = strlen(name);
    idbuf[0] = 0xa2; idbuf[1] = 1; idbuf[2] = 0x1a;
    idbuf[3] = uid >> 24; idbuf[4] = uid >> 16; idbuf[5] = uid >> 8; idbuf[6] = uid;
    idbuf[7] = 3; idbuf[8] = (uint8_t)(0x60 + alen);
    memcpy(idbuf + 9, name, alen);
    uint32_t svc = 0;
    struct tee_ioctl_param rp[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)idbuf, .b = 9 + alen },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    if (tee_invoke(fd, TEE_OBJREF_NULL, QCOMTEE_ROOT_OP_GET_CLIENT_ENV, rp, 2, &svc) < 0 || svc != 0) {
        printf("getClientEnv failed svc=%u\n", svc); close(fd); return 2;
    }
    uint64_t env_id = rp[1].a;

    /* 1. Try loading featenabler TA first */
    uint64_t app_id = TEE_OBJREF_NULL;
    try_load_ta(fd, env_id, ta_base, "featenabler", &app_id);

    /* 2. Now open IPFM (119) and install Smart Transmit license with libloc buffer sizes */
    uint32_t pfm_uid = CPFM_UID;
    struct tee_ioctl_param op[2] = {
        { .attr = TEE_PARAM_UBUF_INPUT, .a = (uint64_t)(uintptr_t)&pfm_uid, .b = 4 },
        { .attr = TEE_PARAM_OBJREF_OUTPUT },
    };
    if (tee_invoke(fd, env_id, ICLIENTENV_OP_OPEN, op, 2, &svc) < 0 || svc != 0) {
        printf("open(IPFM=119) failed svc=%u\n", svc); close(fd); return 3;
    }
    uint64_t pfm_id = op[1].a;
    uint8_t *lic = NULL; size_t lic_len = 0;
    if (read_file(lic_path, &lic, &lic_len) < 0) {
        printf("read_file(%s) failed\n", lic_path); close(fd); return 4;
    }
    uint8_t serial[256] = {0};
    char err_str[1025] = {0};
    uint64_t flags = 0;
    struct tee_ioctl_param ip[4] = {
        { .attr = TEE_PARAM_UBUF_INPUT,  .a = (uint64_t)(uintptr_t)lic,     .b = lic_len },
        { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)serial,  .b = 256 },
        { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)err_str, .b = 1024 },
        { .attr = TEE_PARAM_UBUF_OUTPUT, .a = (uint64_t)(uintptr_t)&flags,  .b = 8 },
    };
    svc = 0;
    int rc = tee_invoke(fd, pfm_id, IPFM_OP_INSTALL_LICENSE, ip, 4, &svc);
    printf("IPFM_InstallLicense(after TA): rc=%d svc=%u(0x%x) s=%llu e=%llu f=%llu flags=0x%llx err='%.*s'\n",
           rc, svc, svc, (unsigned long long)ip[1].b, (unsigned long long)ip[2].b,
           (unsigned long long)ip[3].b, (unsigned long long)flags,
           (int)(ip[2].b < 200 ? ip[2].b : 200), err_str);
    free(lic);
    close(fd);
    return 0;
}
