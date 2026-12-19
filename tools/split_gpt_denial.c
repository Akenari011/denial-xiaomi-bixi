/* Safe, zero-dependency 4K-sector GPT splitter for Xiaomi MIX Flip 2 (bixi).
 * Splits sda34 ("userdata") into:
 *   sda34 ("userdata"): [orig_start .. split_lba - 1]  (preserves type GUID, PARTUUID, attrs)
 *   sda35 ("denial"):   [split_lba  .. orig_end]       (Linux filesystem GUID)
 *
 * Default mode is --dry-run (read-only). Only writes with --yes-write-gpt.
 * Always verifies primary + backup GPT header CRC32 and entry-array CRC32 before writing.
 *
 * Usage:
 *   split-gpt-denial /dev/sda [--split-lba LBA] [--backup FILE] [--yes-write-gpt]
 *
 * Defaults for bixi (4K sectors, 244.30 GiB):
 *   split_lba = 33516544  -> userdata = 116.00 GiB, denial = 116.45 GiB
 */
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/fs.h>

#define SEC_SZ 4096U
#define GPT_SIG "EFI PART"
#define DEFAULT_SPLIT_LBA 33516544ULL
#define BIXI_USERDATA_START 3107840ULL
#define BIXI_USERDATA_END   64041978ULL

static uint32_t crc32_tbl[256];
static void crc32_init(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int j = 0; j < 8; j++)
            c = (c & 1) ? (0xedb88320u ^ (c >> 1)) : (c >> 1);
        crc32_tbl[i] = c;
    }
}
static uint32_t crc32_calc(const uint8_t *buf, size_t len) {
    uint32_t c = 0xffffffffu;
    for (size_t i = 0; i < len; i++)
        c = crc32_tbl[(c ^ buf[i]) & 0xff] ^ (c >> 8);
    return c ^ 0xffffffffu;
}
static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24);
}
static uint64_t rd64(const uint8_t *p) {
    return (uint64_t)rd32(p) | ((uint64_t)rd32(p+4) << 32);
}
static void wr32(uint8_t *p, uint32_t v) {
    p[0]=v&0xff; p[1]=(v>>8)&0xff; p[2]=(v>>16)&0xff; p[3]=(v>>24)&0xff;
}
static void wr64(uint8_t *p, uint64_t v) {
    wr32(p, (uint32_t)(v & 0xffffffffu));
    wr32(p+4, (uint32_t)(v >> 32));
}
static int pread_all(int fd, void *buf, size_t len, uint64_t off) {
    uint8_t *p = buf;
    while (len) {
        ssize_t n = pread(fd, p, len, (off_t)off);
        if (n <= 0) return -1;
        p += n; off += (uint64_t)n; len -= (size_t)n;
    }
    return 0;
}
static int pwrite_all(int fd, const void *buf, size_t len, uint64_t off) {
    const uint8_t *p = buf;
    while (len) {
        ssize_t n = pwrite(fd, p, len, (off_t)off);
        if (n <= 0) return -1;
        p += n; off += (uint64_t)n; len -= (size_t)n;
    }
    return 0;
}
static void decode_name(const uint8_t *ent, char *out, size_t cap) {
    size_t k = 0;
    for (int i = 0; i < 36 && k + 1 < cap; i++) {
        uint16_t ch = (uint16_t)ent[56 + 2*i] | ((uint16_t)ent[56 + 2*i + 1] << 8);
        if (ch == 0) break;
        out[k++] = (ch < 128) ? (char)ch : '?';
    }
    out[k] = '\0';
}
static void encode_name(uint8_t *ent, const char *name) {
    memset(ent + 56, 0, 72);
    for (int i = 0; i < 36 && name[i]; i++) {
        ent[56 + 2*i] = (uint8_t)name[i];
        ent[56 + 2*i + 1] = 0;
    }
}
static void fmt_guid(const uint8_t *g, char *out) {
    sprintf(out, "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        g[3],g[2],g[1],g[0], g[5],g[4], g[7],g[6], g[8],g[9],
        g[10],g[11],g[12],g[13],g[14],g[15]);
}
static int is_zero(const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) if (p[i]) return 0;
    return 1;
}

static uint32_t hdr_crc_check(const uint8_t *hdr) {
    uint32_t hsz = rd32(hdr + 12);
    if (hsz < 92 || hsz > SEC_SZ) return 0;
    uint8_t tmp[SEC_SZ];
    memcpy(tmp, hdr, hsz);
    wr32(tmp + 16, 0);
    return crc32_calc(tmp, hsz);
}

int main(int argc, char **argv) {
    crc32_init();
    if (argc < 2) {
        fprintf(stderr, "Usage: %s DEV [--split-lba LBA] [--backup FILE] [--part-num N] [--skip-bixi-bounds] [--yes-write-gpt]\n", argv[0]);
        return 2;
    }
    const char *dev = argv[1];
    const char *backup = NULL;
    uint64_t split_lba = DEFAULT_SPLIT_LBA;
    int part_num = 34; /* 1-indexed */
    int write_gpt = 0;
    int skip_bounds = 0;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--split-lba") && i + 1 < argc) split_lba = strtoull(argv[++i], NULL, 0);
        else if (!strcmp(argv[i], "--backup") && i + 1 < argc) backup = argv[++i];
        else if (!strcmp(argv[i], "--part-num") && i + 1 < argc) part_num = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--yes-write-gpt")) write_gpt = 1;
        else if (!strcmp(argv[i], "--skip-bixi-bounds")) skip_bounds = 1;
        else { fprintf(stderr, "Unknown arg: %s\n", argv[i]); return 2; }
    }

    int fd = open(dev, write_gpt ? O_RDWR : O_RDONLY);
    if (fd < 0) { perror("open"); return 1; }

    uint8_t phdr[SEC_SZ], bhdr[SEC_SZ];
    if (pread_all(fd, phdr, SEC_SZ, SEC_SZ) != 0) { perror("read primary hdr"); return 1; }
    if (memcmp(phdr, GPT_SIG, 8) != 0) { fprintf(stderr, "ERROR: bad primary GPT signature\n"); return 1; }
    uint32_t phsz = rd32(phdr + 12);
    uint32_t saved_pcrc = rd32(phdr + 16);
    if (hdr_crc_check(phdr) != saved_pcrc) { fprintf(stderr, "ERROR: primary GPT header CRC mismatch\n"); return 1; }

    uint64_t my_lba = rd64(phdr + 24);
    uint64_t alt_lba = rd64(phdr + 32);
    uint64_t first_usable = rd64(phdr + 40);
    uint64_t last_usable = rd64(phdr + 48);
    uint64_t p_ent_lba = rd64(phdr + 72);
    uint32_t n_ent = rd32(phdr + 80);
    uint32_t ent_sz = rd32(phdr + 84);
    uint32_t saved_ecrc = rd32(phdr + 88);
    if (my_lba != 1 || ent_sz < 128 || n_ent < (uint32_t)(part_num + 1)) {
        fprintf(stderr, "ERROR: unexpected GPT geometry (my_lba=%llu n_ent=%u ent_sz=%u)\n",
                (unsigned long long)my_lba, n_ent, ent_sz);
        return 1;
    }
    size_t arr_sz = (size_t)n_ent * ent_sz;
    uint8_t *ents = calloc(1, arr_sz);
    uint8_t *bents = calloc(1, arr_sz);
    if (!ents || !bents) { fprintf(stderr, "OOM\n"); return 1; }
    if (pread_all(fd, ents, arr_sz, p_ent_lba * SEC_SZ) != 0) { perror("read primary entries"); return 1; }
    if (crc32_calc(ents, arr_sz) != saved_ecrc) { fprintf(stderr, "ERROR: primary entry array CRC mismatch\n"); return 1; }

    if (pread_all(fd, bhdr, SEC_SZ, alt_lba * SEC_SZ) != 0) { perror("read backup hdr"); return 1; }
    if (memcmp(bhdr, GPT_SIG, 8) != 0) { fprintf(stderr, "ERROR: bad backup GPT signature\n"); return 1; }
    if (hdr_crc_check(bhdr) != rd32(bhdr + 16)) { fprintf(stderr, "ERROR: backup GPT header CRC mismatch\n"); return 1; }
    uint64_t b_ent_lba = rd64(bhdr + 72);
    if (pread_all(fd, bents, arr_sz, b_ent_lba * SEC_SZ) != 0) { perror("read backup entries"); return 1; }
    if (crc32_calc(bents, arr_sz) != rd32(bhdr + 88)) { fprintf(stderr, "ERROR: backup entry array CRC mismatch\n"); return 1; }
    if (memcmp(ents, bents, arr_sz) != 0) { fprintf(stderr, "ERROR: primary & backup entry arrays differ\n"); return 1; }

    uint8_t *u = ents + (size_t)(part_num - 1) * ent_sz;
    uint8_t *d = ents + (size_t)part_num * ent_sz;
    char uname[40], dname[40], uguid[40];
    decode_name(u, uname, sizeof(uname));
    decode_name(d, dname, sizeof(dname));
    fmt_guid(u + 16, uguid);
    uint64_t u_start = rd64(u + 32);
    uint64_t u_end = rd64(u + 40);

    printf("PRIMARY & BACKUP GPT VERIFIED OK (sec=%u, alt_lba=%llu, n_ent=%u, ent_sz=%u)\n",
           SEC_SZ, (unsigned long long)alt_lba, n_ent, ent_sz);
    printf("CURRENT part%d '%s': LBA %llu..%llu (%.2f GiB), PARTUUID=%s\n",
           part_num, uname, (unsigned long long)u_start, (unsigned long long)u_end,
           (double)(u_end - u_start + 1) * SEC_SZ / (1024.0*1024.0*1024.0), uguid);

    if (strcmp(uname, "userdata") != 0) {
        fprintf(stderr, "ERROR: part%d name is '%s', expected 'userdata'\n", part_num, uname);
        return 1;
    }
    if (!is_zero(d, 16)) {
        fprintf(stderr, "ERROR: part%d is NOT empty (name='%s')! Refusing to overwrite.\n", part_num + 1, dname);
        return 1;
    }
    if (!skip_bounds && (u_start != BIXI_USERDATA_START || u_end != BIXI_USERDATA_END)) {
        fprintf(stderr, "ERROR: unexpected bixi userdata bounds %llu..%llu (expected %llu..%llu)\n",
                (unsigned long long)u_start, (unsigned long long)u_end,
                (unsigned long long)BIXI_USERDATA_START, (unsigned long long)BIXI_USERDATA_END);
        return 1;
    }
    if (split_lba <= u_start + 256 || split_lba >= u_end - 256 || split_lba < first_usable || u_end > last_usable) {
        fprintf(stderr, "ERROR: invalid split_lba=%llu for range %llu..%llu\n",
                (unsigned long long)split_lba, (unsigned long long)u_start, (unsigned long long)u_end);
        return 1;
    }

    printf("NEW     part%d 'userdata': LBA %llu..%llu (%.2f GiB, PARTUUID preserved)\n",
           part_num, (unsigned long long)u_start, (unsigned long long)(split_lba - 1),
           (double)(split_lba - u_start) * SEC_SZ / (1024.0*1024.0*1024.0));
    printf("NEW     part%d 'denial':   LBA %llu..%llu (%.2f GiB, Linux fs GUID)\n",
           part_num + 1, (unsigned long long)split_lba, (unsigned long long)u_end,
           (double)(u_end - split_lba + 1) * SEC_SZ / (1024.0*1024.0*1024.0));

    if (!write_gpt) {
        printf("DRY-RUN OK (nothing written). Re-run with --yes-write-gpt to apply.\n");
        return 0;
    }

    if (backup) {
        int bfd = open(backup, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (bfd < 0) { perror("open backup"); return 1; }
        /* Store primary hdr + primary entries + backup hdr */
        if (write(bfd, phdr, SEC_SZ) != (ssize_t)SEC_SZ ||
            write(bfd, ents, arr_sz) != (ssize_t)arr_sz ||
            write(bfd, bhdr, SEC_SZ) != (ssize_t)SEC_SZ) {
            perror("write backup"); close(bfd); return 1;
        }
        fsync(bfd); close(bfd);
        printf("Saved original GPT backup to %s\n", backup);
    }

    /* Shrink userdata */
    wr64(u + 40, split_lba - 1);

    /* Create denial entry: Linux filesystem data 0FC63DAF-8483-4772-8E79-3D69D8477DE4 */
    memset(d, 0, ent_sz);
    static const uint8_t linux_fs_guid[16] = {
        0xaf,0x3d,0xc6,0x0f, 0x83,0x84, 0x72,0x47, 0x8e,0x79, 0x3d,0x69,0xd8,0x47,0x7d,0xe4
    };
    static const uint8_t denial_partuuid[16] = {
        0x42,0x49,0x44,0x45, 0x4e,0x49, 0x41,0x4c, 0x90,0x01, 0x62,0x69,0x78,0x69,0x00,0x35
    };
    memcpy(d, linux_fs_guid, 16);
    memcpy(d + 16, denial_partuuid, 16);
    wr64(d + 32, split_lba);
    wr64(d + 40, u_end);
    wr64(d + 48, 0);
    encode_name(d, "denial");

    uint32_t new_ecrc = crc32_calc(ents, arr_sz);
    wr32(phdr + 88, new_ecrc);
    wr32(phdr + 16, 0);
    wr32(phdr + 16, crc32_calc(phdr, phsz));

    uint32_t bhsz = rd32(bhdr + 12);
    wr32(bhdr + 88, new_ecrc);
    wr32(bhdr + 16, 0);
    wr32(bhdr + 16, crc32_calc(bhdr, bhsz));

    /* Write backup first, then primary (atomic safety order) */
    if (pwrite_all(fd, ents, arr_sz, b_ent_lba * SEC_SZ) != 0 ||
        pwrite_all(fd, bhdr, SEC_SZ, alt_lba * SEC_SZ) != 0 ||
        fsync(fd) != 0) {
        perror("write backup GPT"); return 1;
    }
    if (pwrite_all(fd, ents, arr_sz, p_ent_lba * SEC_SZ) != 0 ||
        pwrite_all(fd, phdr, SEC_SZ, SEC_SZ) != 0 ||
        fsync(fd) != 0) {
        perror("write primary GPT"); return 1;
    }
    int rr = ioctl(fd, BLKRRPART);
    printf("GPT WRITTEN & SYNCED! (BLKRRPART rc=%d; reboot to refresh kernel partition table if needed)\n", rr);
    close(fd);
    return 0;
}
