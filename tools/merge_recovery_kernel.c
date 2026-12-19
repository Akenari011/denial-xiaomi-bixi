/* Zero-dependency GKI v3/v4 recovery standalone kernel merger with unsigned AVB SHA-256 footer.
 * Injects the kernel payload from STOCK_BOOT into STOCK_RECOVERY while keeping recovery's
 * header (os_version, cmdline, header_version) and ramdisk intact, filling the full recovery
 * partition size with an unsigned AVB0/AVBf footer (algorithm=NONE, preserving descriptors/salt).
 *
 * Usage: merge-recovery-kernel STOCK_BOOT STOCK_RECOVERY OUTPUT_RECOVERY
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PAGE_SIZE 4096ULL
#define AVB_FOOTER_SIZE 64ULL
#define AVB_VBMETA_HDR_SIZE 256ULL
#define AVB_HASH_DESC_FIXED 132ULL
#define AVB_TAG_HASH 2ULL

#define HDR_KERNEL_SIZE 8
#define HDR_RAMDISK_SIZE 12
#define HDR_HEADER_SIZE 20
#define HDR_VERSION 40
#define HDR_SIGNATURE_SIZE 1580

/* Minimal FIPS 180-4 SHA-256 */
static const uint32_t K256[64] = {
    0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
    0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
    0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
    0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
    0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
    0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
    0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
    0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
};
typedef struct { uint32_t h[8]; uint64_t nbits; uint8_t buf[64]; size_t blen; } sha256_ctx;
static uint32_t ror(uint32_t x, unsigned n) { return (x >> n) | (x << (32 - n)); }
static void sha256_block(sha256_ctx *c, const uint8_t *b) {
    uint32_t w[64], a, bv, cv, d, e, f, g, h, s0, s1, ch, maj, t1, t2;
    for (int i = 0; i < 16; i++)
        w[i] = ((uint32_t)b[4*i]<<24)|((uint32_t)b[4*i+1]<<16)|((uint32_t)b[4*i+2]<<8)|b[4*i+3];
    for (int i = 16; i < 64; i++) {
        s0 = ror(w[i-15],7)^ror(w[i-15],18)^(w[i-15]>>3);
        s1 = ror(w[i-2],17)^ror(w[i-2],19)^(w[i-2]>>10);
        w[i] = w[i-16] + s0 + w[i-7] + s1;
    }
    a=c->h[0]; bv=c->h[1]; cv=c->h[2]; d=c->h[3]; e=c->h[4]; f=c->h[5]; g=c->h[6]; h=c->h[7];
    for (int i = 0; i < 64; i++) {
        s1 = ror(e,6)^ror(e,11)^ror(e,25);
        ch = (e&f)^((~e)&g);
        t1 = h + s1 + ch + K256[i] + w[i];
        s0 = ror(a,2)^ror(a,13)^ror(a,22);
        maj = (a&bv)^(a&cv)^(bv&cv);
        t2 = s0 + maj;
        h=g; g=f; f=e; e=d+t1; d=cv; cv=bv; bv=a; a=t1+t2;
    }
    c->h[0]+=a; c->h[1]+=bv; c->h[2]+=cv; c->h[3]+=d;
    c->h[4]+=e; c->h[5]+=f; c->h[6]+=g; c->h[7]+=h;
}
static void sha256_init(sha256_ctx *c) {
    c->h[0]=0x6a09e667u; c->h[1]=0xbb67ae85u; c->h[2]=0x3c6ef372u; c->h[3]=0xa54ff53au;
    c->h[4]=0x510e527fu; c->h[5]=0x9b05688cu; c->h[6]=0x1f83d9abu; c->h[7]=0x5be0cd19u;
    c->nbits=0; c->blen=0;
}
static void sha256_update(sha256_ctx *c, const uint8_t *data, size_t len) {
    c->nbits += (uint64_t)len * 8ULL;
    while (len > 0) {
        size_t take = 64 - c->blen;
        if (take > len) take = len;
        memcpy(c->buf + c->blen, data, take);
        c->blen += take; data += take; len -= take;
        if (c->blen == 64) { sha256_block(c, c->buf); c->blen = 0; }
    }
}
static void sha256_final(sha256_ctx *c, uint8_t out[32]) {
    uint64_t nb = c->nbits;
    uint8_t pad = 0x80;
    c->buf[c->blen++] = pad;
    if (c->blen > 56) {
        memset(c->buf + c->blen, 0, 64 - c->blen);
        sha256_block(c, c->buf);
        c->blen = 0;
    }
    memset(c->buf + c->blen, 0, 56 - c->blen);
    for (int i = 0; i < 8; i++) c->buf[56 + i] = (uint8_t)(nb >> (56 - 8*i));
    sha256_block(c, c->buf);
    for (int i = 0; i < 8; i++) {
        out[4*i]   = (uint8_t)(c->h[i] >> 24);
        out[4*i+1] = (uint8_t)(c->h[i] >> 16);
        out[4*i+2] = (uint8_t)(c->h[i] >> 8);
        out[4*i+3] = (uint8_t)(c->h[i]);
    }
}

static uint32_t rd_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24);
}
static void wr_le32(uint8_t *p, uint32_t v) {
    p[0]=(uint8_t)v; p[1]=(uint8_t)(v>>8); p[2]=(uint8_t)(v>>16); p[3]=(uint8_t)(v>>24);
}
static uint32_t rd_be32(const uint8_t *p) {
    return ((uint32_t)p[0]<<24) | ((uint32_t)p[1]<<16) | ((uint32_t)p[2]<<8) | p[3];
}
static void wr_be32(uint8_t *p, uint32_t v) {
    p[0]=(uint8_t)(v>>24); p[1]=(uint8_t)(v>>16); p[2]=(uint8_t)(v>>8); p[3]=(uint8_t)v;
}
static uint64_t rd_be64(const uint8_t *p) {
    return ((uint64_t)rd_be32(p) << 32) | rd_be32(p + 4);
}
static void wr_be64(uint8_t *p, uint64_t v) {
    wr_be32(p, (uint32_t)(v >> 32)); wr_be32(p + 4, (uint32_t)v);
}
static uint64_t align_up(uint64_t v, uint64_t a) { return (v + a - 1) / a * a; }

static uint8_t *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s: %s\n", path, strerror(errno)); exit(1); }
    if (fseek(f, 0, SEEK_END) != 0) { perror("fseek"); exit(1); }
    long sz = ftell(f);
    if (sz < 0) { perror("ftell"); exit(1); }
    if (fseek(f, 0, SEEK_SET) != 0) { perror("fseek"); exit(1); }
    uint8_t *buf = malloc((size_t)sz ? (size_t)sz : 1);
    if (!buf) { fprintf(stderr, "oom\n"); exit(1); }
    if (sz > 0 && fread(buf, 1, (size_t)sz, f) != (size_t)sz) { fprintf(stderr, "short read %s\n", path); exit(1); }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: %s STOCK_BOOT STOCK_RECOVERY OUTPUT_RECOVERY\n", argv[0]);
        return 2;
    }
    const char *boot_path = argv[1];
    const char *rec_path = argv[2];
    const char *out_path = argv[3];

    size_t boot_len = 0, rec_len = 0;
    uint8_t *boot = read_file(boot_path, &boot_len);
    uint8_t *rec = read_file(rec_path, &rec_len);

    /* Validate STOCK_BOOT (header v3/v4, carries non-empty kernel) */
    if (boot_len < PAGE_SIZE || memcmp(boot, "ANDROID!", 8) != 0) {
        fprintf(stderr, "boot image is not an Android boot image\n"); return 1;
    }
    uint32_t boot_ver = rd_le32(boot + HDR_VERSION);
    if (boot_ver != 3 && boot_ver != 4) {
        fprintf(stderr, "unsupported boot header version: %u (expected 3 or 4)\n", boot_ver); return 1;
    }
    uint32_t krn_sz = rd_le32(boot + HDR_KERNEL_SIZE);
    if (krn_sz == 0 || (uint64_t)PAGE_SIZE + (uint64_t)krn_sz > (uint64_t)boot_len) {
        fprintf(stderr, "invalid boot kernel size: %u (image size %zu)\n", krn_sz, boot_len); return 1;
    }
    const uint8_t *krn = boot + PAGE_SIZE;
    if (krn_sz >= 60 && memcmp(krn + 56, "ARMd", 4) != 0) {
        fprintf(stderr, "WARN: boot kernel does not carry uncompressed ARM64 Image magic 'ARMd' (continuing)\n");
    }

    /* Validate STOCK_RECOVERY (header v3/v4, carries non-empty ramdisk + AVBf footer) */
    if (rec_len < PAGE_SIZE + AVB_FOOTER_SIZE || memcmp(rec, "ANDROID!", 8) != 0) {
        fprintf(stderr, "recovery image is not an Android boot image\n"); return 1;
    }
    uint32_t rec_ver = rd_le32(rec + HDR_VERSION);
    if (rec_ver != 3 && rec_ver != 4) {
        fprintf(stderr, "unsupported recovery header version: %u (expected 3 or 4)\n", rec_ver); return 1;
    }
    uint32_t rec_hdr_sz = rd_le32(rec + HDR_HEADER_SIZE);
    if ((rec_ver == 3 && rec_hdr_sz < 1580) || (rec_ver == 4 && rec_hdr_sz < 1584) || rec_hdr_sz > PAGE_SIZE) {
        fprintf(stderr, "unexpected recovery header_size: %u for v%u\n", rec_hdr_sz, rec_ver); return 1;
    }
    uint32_t old_rec_krn_sz = rd_le32(rec + HDR_KERNEL_SIZE);
    uint32_t rd_sz = rd_le32(rec + HDR_RAMDISK_SIZE);
    uint64_t old_rd_pos = PAGE_SIZE + align_up(old_rec_krn_sz, PAGE_SIZE);
    if (rd_sz == 0 || old_rd_pos + (uint64_t)rd_sz > (uint64_t)rec_len - AVB_FOOTER_SIZE) {
        fprintf(stderr, "invalid recovery ramdisk offset/size: pos=%llu size=%u (image %zu)\n",
                (unsigned long long)old_rd_pos, rd_sz, rec_len);
        return 1;
    }
    if (old_rec_krn_sz > 0) {
        fprintf(stderr, "NOTE: recovery already contains a %u-byte kernel; replacing it\n", old_rec_krn_sz);
    }
    const uint8_t *ramdisk = rec + old_rd_pos;

    /* Parse recovery AVBf footer and AVB0 vbmeta block */
    const uint8_t *ftr = rec + rec_len - AVB_FOOTER_SIZE;
    if (memcmp(ftr, "AVBf", 4) != 0) {
        fprintf(stderr, "recovery image missing AVBf footer (must be a full partition image)\n"); return 1;
    }
    uint64_t vb_off = rd_be64(ftr + 20);
    uint64_t vb_sz = rd_be64(ftr + 28);
    if (vb_off > rec_len || vb_sz < AVB_VBMETA_HDR_SIZE || vb_off + vb_sz > rec_len - AVB_FOOTER_SIZE) {
        fprintf(stderr, "invalid recovery vbmeta offset/size\n"); return 1;
    }
    const uint8_t *vbh = rec + vb_off;
    if (memcmp(vbh, "AVB0", 4) != 0) {
        fprintf(stderr, "recovery vbmeta missing AVB0 magic\n"); return 1;
    }
    uint64_t auth_sz = rd_be64(vbh + 12);
    uint64_t aux_sz = rd_be64(vbh + 20);
    uint64_t desc_off = rd_be64(vbh + 96);
    uint64_t desc_sz = rd_be64(vbh + 104);
    if (vb_off + AVB_VBMETA_HDR_SIZE + auth_sz > rec_len ||
        aux_sz > rec_len - (vb_off + AVB_VBMETA_HDR_SIZE + auth_sz) ||
        desc_off > aux_sz || desc_sz > aux_sz - desc_off) {
        fprintf(stderr, "invalid recovery vbmeta descriptor bounds\n"); return 1;
    }
    const uint8_t *descs = vbh + AVB_VBMETA_HDR_SIZE + auth_sz + desc_off;

    /* Rebuild descriptors: keep non-hash descriptors, rewrite hash descriptor for merged image */
    uint8_t *new_descs = calloc(1, (size_t)desc_sz + 512);
    if (!new_descs) { fprintf(stderr, "oom\n"); return 1; }
    size_t new_desc_len = 0;
    int found_hash = 0;
    size_t hash_desc_pos = 0;
    uint32_t salt_len = 0, pn_len = 0, hflags = 0;
    const uint8_t *salt_ptr = NULL;

    size_t pos = 0;
    while (pos + 16 <= desc_sz) {
        uint64_t tag = rd_be64(descs + pos);
        uint64_t nbf = rd_be64(descs + pos + 8);
        if (nbf > desc_sz - pos - 16) { fprintf(stderr, "truncated AVB descriptor\n"); return 1; }
        size_t total = 16 + (size_t)nbf;
        if (tag == AVB_TAG_HASH) {
            if (found_hash) { fprintf(stderr, "multiple hash descriptors unsupported\n"); return 1; }
            if (total < AVB_HASH_DESC_FIXED) { fprintf(stderr, "bad hash descriptor size\n"); return 1; }
            pn_len = rd_be32(descs + pos + 56);
            salt_len = rd_be32(descs + pos + 60);
            uint32_t dig_len = rd_be32(descs + pos + 64);
            hflags = rd_be32(descs + pos + 68);
            if ((uint64_t)AVB_HASH_DESC_FIXED + pn_len + salt_len + dig_len > total) {
                fprintf(stderr, "corrupt hash descriptor lengths\n"); return 1;
            }
            const uint8_t *pn_ptr = descs + pos + AVB_HASH_DESC_FIXED;
            salt_ptr = pn_ptr + pn_len;
            size_t new_h_unpadded = AVB_HASH_DESC_FIXED + pn_len + salt_len + 32;
            size_t new_h_total = (size_t)align_up(new_h_unpadded, 8);
            hash_desc_pos = new_desc_len;
            wr_be64(new_descs + hash_desc_pos, AVB_TAG_HASH);
            wr_be64(new_descs + hash_desc_pos + 8, new_h_total - 16);
            memcpy(new_descs + hash_desc_pos + 24, "sha256", 6);
            wr_be32(new_descs + hash_desc_pos + 56, pn_len);
            wr_be32(new_descs + hash_desc_pos + 60, salt_len);
            wr_be32(new_descs + hash_desc_pos + 64, 32);
            wr_be32(new_descs + hash_desc_pos + 68, hflags);
            if (pn_len > 0) memcpy(new_descs + hash_desc_pos + AVB_HASH_DESC_FIXED, pn_ptr, pn_len);
            if (salt_len > 0) memcpy(new_descs + hash_desc_pos + AVB_HASH_DESC_FIXED + pn_len, salt_ptr, salt_len);
            new_desc_len += new_h_total;
            found_hash = 1;
        } else {
            memcpy(new_descs + new_desc_len, descs + pos, total);
            new_desc_len += total;
        }
        pos += total;
    }
    if (!found_hash) { fprintf(stderr, "recovery vbmeta has no hash descriptor\n"); return 1; }

    uint64_t new_aux_sz = align_up(new_desc_len, 64);
    uint64_t new_vb_sz = AVB_VBMETA_HDR_SIZE + new_aux_sz;
    uint64_t padded_krn = align_up(krn_sz, PAGE_SIZE);
    uint64_t padded_rd = align_up(rd_sz, PAGE_SIZE);
    uint64_t new_img_sz = PAGE_SIZE + padded_krn + padded_rd;
    uint64_t needed_end = new_img_sz + align_up(new_vb_sz, PAGE_SIZE) + PAGE_SIZE;
    if (needed_end > (uint64_t)rec_len) {
        fprintf(stderr, "merged recovery too large: need %llu bytes (img=%llu, vb=%llu), partition is %zu bytes\n",
                (unsigned long long)needed_end, (unsigned long long)new_img_sz,
                (unsigned long long)new_vb_sz, rec_len);
        return 1;
    }

    uint8_t *out = calloc(1, rec_len);
    if (!out) { fprintf(stderr, "oom\n"); return 1; }
    /* Copy recovery header page; update kernel_size and clear v4 boot signature_size. */
    memcpy(out, rec, PAGE_SIZE);
    wr_le32(out + HDR_KERNEL_SIZE, krn_sz);
    wr_le32(out + HDR_RAMDISK_SIZE, rd_sz);
    if (rec_ver == 4) wr_le32(out + HDR_SIGNATURE_SIZE, 0);
    /* Copy boot kernel and recovery ramdisk at page-aligned offsets. */
    memcpy(out + PAGE_SIZE, krn, krn_sz);
    memcpy(out + PAGE_SIZE + padded_krn, ramdisk, rd_sz);

    /* Compute SHA-256(salt || out[0..new_img_sz]). */
    uint8_t digest[32];
    sha256_ctx sc;
    sha256_init(&sc);
    if (salt_len > 0) sha256_update(&sc, salt_ptr, salt_len);
    sha256_update(&sc, out, (size_t)new_img_sz);
    sha256_final(&sc, digest);

    wr_be64(new_descs + hash_desc_pos + 16, new_img_sz);
    memcpy(new_descs + hash_desc_pos + AVB_HASH_DESC_FIXED + pn_len + salt_len, digest, 32);

    /* Write unsigned AVB0 vbmeta block right after new_img_sz (4 KiB aligned). */
    uint8_t *ovb = out + new_img_sz;
    memcpy(ovb, vbh, AVB_VBMETA_HDR_SIZE);
    wr_be64(ovb + 12, 0);              /* authentication_data_block_size */
    wr_be64(ovb + 20, new_aux_sz);     /* auxiliary_data_block_size */
    wr_be32(ovb + 28, 0);              /* algorithm_type = NONE */
    memset(ovb + 32, 0, 64);           /* hash/sig/pubkey/metadata offsets & sizes */
    wr_be64(ovb + 96, 0);              /* descriptors_offset */
    wr_be64(ovb + 104, new_desc_len);  /* descriptors_size */
    memcpy(ovb + AVB_VBMETA_HDR_SIZE, new_descs, new_desc_len);

    /* Write AVBf footer at end of partition image. */
    uint8_t *oftr = out + rec_len - AVB_FOOTER_SIZE;
    memcpy(oftr, "AVBf", 4);
    wr_be32(oftr + 4, 1);              /* version_major */
    wr_be32(oftr + 8, 0);              /* version_minor */
    wr_be64(oftr + 12, new_img_sz);    /* original_image_size */
    wr_be64(oftr + 20, new_img_sz);    /* vbmeta_offset */
    wr_be64(oftr + 28, new_vb_sz);     /* vbmeta_size */

    FILE *fo = fopen(out_path, "wb");
    if (!fo) { fprintf(stderr, "cannot write %s: %s\n", out_path, strerror(errno)); return 1; }
    if (fwrite(out, 1, rec_len, fo) != rec_len) { fprintf(stderr, "short write %s\n", out_path); return 1; }
    if (fclose(fo) != 0) { perror("fclose"); return 1; }

    uint8_t full_sha[32];
    sha256_init(&sc);
    sha256_update(&sc, out, rec_len);
    sha256_final(&sc, full_sha);
    printf("wrote %s (%zu bytes, kernel=%u, ramdisk=%u, img=%llu, headroom=%llu, hdr=v%u, sha256=",
           out_path, rec_len, krn_sz, rd_sz, (unsigned long long)new_img_sz,
           (unsigned long long)((uint64_t)rec_len - needed_end), rec_ver);
    for (int i = 0; i < 32; i++) printf("%02x", full_sha[i]);
    printf(")\n");

    free(new_descs); free(out); free(boot); free(rec);
    return 0;
}
