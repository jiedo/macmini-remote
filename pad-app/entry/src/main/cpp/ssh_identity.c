#include "libssh2_priv.h"
#include "misc.h"
#include "ssh_identity.h"

#include <mbedtls/ecdsa.h>
#include <mbedtls/md.h>
#include <mbedtls/pk.h>
#include <mbedtls/platform_util.h>
#include <mbedtls/rsa.h>

typedef struct {
    const char *method; /* key type on the wire */
    const char *name;   /* curve name inside the public key */
    mbedtls_ecp_group_id group;
    mbedtls_md_type_t hash;
} ecdsa_curve;

static const ecdsa_curve kCurves[] = {
    { "ecdsa-sha2-nistp256", "nistp256", MBEDTLS_ECP_DP_SECP256R1, MBEDTLS_MD_SHA256 },
    { "ecdsa-sha2-nistp384", "nistp384", MBEDTLS_ECP_DP_SECP384R1, MBEDTLS_MD_SHA384 },
    { "ecdsa-sha2-nistp521", "nistp521", MBEDTLS_ECP_DP_SECP521R1, MBEDTLS_MD_SHA512 },
};

struct ssh_identity {
    enum { IDENTITY_RSA, IDENTITY_ECDSA, IDENTITY_ED25519 } kind;
    unsigned char public_blob[256]; /* ECDSA and Ed25519 */
    size_t public_blob_len;
    unsigned char seed[32];
    ed25519_sign_fn sign;
    mbedtls_pk_context pk; /* ECDSA */
    const ecdsa_curve *curve;
    char rsa_pem[16 * 1024];
};

static int random_bytes(void *context, unsigned char *output, size_t len) {
    (void)context;
    return _libssh2_random(output, len) ? MBEDTLS_ERR_ECP_RANDOM_FAILED : 0;
}

/* MARK: Loading */

static int load_ed25519(ssh_identity *identity, struct string_buf *buf) {
    unsigned char *public_key = NULL;
    unsigned char *private_key = NULL;
    size_t public_len = 0;
    size_t private_len = 0;
    if (_libssh2_get_string(buf, &public_key, &public_len) || public_len != 32 ||
        _libssh2_get_string(buf, &private_key, &private_len) || private_len != 64) {
        return -1;
    }
    unsigned char *p = identity->public_blob;
    _libssh2_store_str(&p, "ssh-ed25519", 11);
    _libssh2_store_str(&p, (const char *)public_key, 32);
    identity->public_blob_len = (size_t)(p - identity->public_blob);
    memcpy(identity->seed, private_key, 32);
    identity->kind = IDENTITY_ED25519;
    return 0;
}

/* Expects `identity->pk` to hold the private scalar and the public point. */
static int finish_ecdsa(ssh_identity *identity) {
    mbedtls_ecp_keypair *ec = mbedtls_pk_ec(identity->pk);
    const mbedtls_ecp_group_id group = mbedtls_ecp_keypair_get_group_id(ec);
    for (size_t i = 0; i < ARRAY_SIZE(kCurves); i++) {
        if (kCurves[i].group == group) {
            identity->curve = &kCurves[i];
        }
    }
    unsigned char point[MBEDTLS_ECP_MAX_PT_LEN];
    size_t point_len = 0;
    if (!identity->curve || mbedtls_ecp_write_public_key(ec, MBEDTLS_ECP_PF_UNCOMPRESSED, &point_len,
                                                         point, sizeof(point)) != 0) {
        return -1;
    }
    unsigned char *p = identity->public_blob;
    _libssh2_store_str(&p, identity->curve->method, strlen(identity->curve->method));
    _libssh2_store_str(&p, identity->curve->name, strlen(identity->curve->name));
    _libssh2_store_str(&p, (const char *)point, point_len);
    identity->public_blob_len = (size_t)(p - identity->public_blob);
    identity->kind = IDENTITY_ECDSA;
    return 0;
}

static int load_ecdsa(ssh_identity *identity, mbedtls_ecp_group_id group, struct string_buf *buf) {
    unsigned char *skipped = NULL;
    unsigned char *scalar = NULL;
    size_t skipped_len = 0;
    size_t scalar_len = 0;
    /* Curve name and public point come first; the point is derived again below. */
    if (_libssh2_get_string(buf, &skipped, &skipped_len) || _libssh2_get_string(buf, &skipped, &skipped_len) ||
        _libssh2_get_bignum_bytes(buf, &scalar, &scalar_len)) {
        return -1;
    }
    if (mbedtls_pk_setup(&identity->pk, mbedtls_pk_info_from_type(MBEDTLS_PK_ECKEY)) != 0 ||
        mbedtls_ecp_read_key(group, mbedtls_pk_ec(identity->pk), scalar, scalar_len) != 0 ||
        mbedtls_ecp_keypair_calc_public(mbedtls_pk_ec(identity->pk), random_bytes, NULL) != 0) {
        return -1;
    }
    return finish_ecdsa(identity);
}

static int load_rsa(ssh_identity *identity, struct string_buf *buf) {
    /* Container order: n, e, d, iqmp, p, q. */
    unsigned char *part[6];
    size_t len[6];
    for (int i = 0; i < 6; i++) {
        if (_libssh2_get_bignum_bytes(buf, &part[i], &len[i])) {
            return -1;
        }
    }
    if (mbedtls_pk_setup(&identity->pk, mbedtls_pk_info_from_type(MBEDTLS_PK_RSA)) != 0) {
        return -1;
    }
    mbedtls_rsa_context *rsa = mbedtls_pk_rsa(identity->pk);
    if (mbedtls_rsa_import_raw(rsa, part[0], len[0], part[4], len[4], part[5], len[5],
                               part[2], len[2], part[1], len[1]) != 0 ||
        mbedtls_rsa_complete(rsa) != 0) {
        return -1;
    }
    identity->kind = IDENTITY_RSA;
    return mbedtls_pk_write_key_pem(&identity->pk, (unsigned char *)identity->rsa_pem, sizeof(identity->rsa_pem));
}

static int load_openssh(ssh_identity *identity, LIBSSH2_SESSION *session, const char *key, const char *passphrase) {
    struct string_buf *buf = NULL;
    unsigned char *name = NULL;
    size_t name_len = 0;
    int rc = -1;
    if (_libssh2_openssh_pem_parse_memory(session, (const unsigned char *)passphrase, key, strlen(key), &buf) == 0 &&
        _libssh2_get_string(buf, &name, &name_len) == 0) {
        if (name_len == 11 && memcmp(name, "ssh-ed25519", 11) == 0) {
            rc = load_ed25519(identity, buf);
        } else if (name_len == 7 && memcmp(name, "ssh-rsa", 7) == 0) {
            rc = load_rsa(identity, buf);
        } else {
            for (size_t i = 0; i < ARRAY_SIZE(kCurves); i++) {
                if (name_len == strlen(kCurves[i].method) && memcmp(name, kCurves[i].method, name_len) == 0) {
                    rc = load_ecdsa(identity, kCurves[i].group, buf);
                    break;
                }
            }
        }
    }
    if (buf) {
        mbedtls_platform_zeroize(buf->data, buf->len);
        _libssh2_string_buf_free(session, buf);
    }
    return rc;
}

static int load_pem(ssh_identity *identity, const char *key, const char *passphrase) {
    if (mbedtls_pk_parse_key(&identity->pk, (const unsigned char *)key, strlen(key) + 1,
                             (const unsigned char *)passphrase, passphrase ? strlen(passphrase) : 0,
                             random_bytes, NULL) != 0) {
        return -1;
    }
    if (mbedtls_pk_get_type(&identity->pk) == MBEDTLS_PK_ECKEY) {
        return finish_ecdsa(identity);
    }
    identity->kind = IDENTITY_RSA;
    return mbedtls_pk_write_key_pem(&identity->pk, (unsigned char *)identity->rsa_pem, sizeof(identity->rsa_pem));
}

ssh_identity *ssh_identity_load(LIBSSH2_SESSION *session, const char *key, const char *passphrase,
                                ed25519_sign_fn sign) {
    ssh_identity *identity = calloc(1, sizeof(*identity));
    if (!identity) {
        return NULL;
    }
    mbedtls_pk_init(&identity->pk);
    identity->sign = sign;
    const int rc = strstr(key, "BEGIN OPENSSH PRIVATE KEY") ? load_openssh(identity, session, key, passphrase)
                                                            : load_pem(identity, key, passphrase);
    if (rc != 0) {
        ssh_identity_free(identity);
        return NULL;
    }
    return identity;
}

void ssh_identity_free(ssh_identity *identity) {
    if (identity) {
        mbedtls_pk_free(&identity->pk);
        mbedtls_platform_zeroize(identity, sizeof(*identity));
        free(identity);
    }
}

/* MARK: Signing */

static size_t store_mpi(unsigned char **p, const mbedtls_mpi *value) {
    /* SSH integers are signed, so a set top bit needs a leading zero; bitlen / 8 + 1 reserves it. */
    const size_t len = mbedtls_mpi_bitlen(value) / 8 + 1;
    _libssh2_store_u32(p, (uint32_t)len);
    mbedtls_mpi_write_binary(value, *p, len);
    *p += len;
    return len + 4;
}

static int sign_ecdsa(const ssh_identity *identity, const unsigned char *data, size_t data_len,
                      unsigned char *signature, size_t *signature_len) {
    const mbedtls_md_info_t *md = mbedtls_md_info_from_type(identity->curve->hash);
    unsigned char hash[MBEDTLS_MD_MAX_SIZE];
    mbedtls_ecp_group group;
    mbedtls_mpi d, r, s;
    mbedtls_ecp_group_init(&group);
    mbedtls_mpi_init(&d);
    mbedtls_mpi_init(&r);
    mbedtls_mpi_init(&s);
    int rc = mbedtls_md(md, data, data_len, hash);
    if (rc == 0) {
        rc = mbedtls_ecp_export(mbedtls_pk_ec(identity->pk), &group, &d, NULL);
    }
    if (rc == 0) {
        rc = mbedtls_ecdsa_sign(&group, &r, &s, &d, hash, mbedtls_md_get_size(md), random_bytes, NULL);
    }
    if (rc == 0) {
        *signature_len = store_mpi(&signature, &r);
        *signature_len += store_mpi(&signature, &s);
    }
    mbedtls_mpi_free(&s);
    mbedtls_mpi_free(&r);
    mbedtls_mpi_free(&d);
    mbedtls_ecp_group_free(&group);
    return rc;
}

static LIBSSH2_USERAUTH_PUBLICKEY_SIGN_FUNC(sign_with_identity) {
    const ssh_identity *identity = *abstract;
    unsigned char *signature = LIBSSH2_ALLOC(session, 2 * (4 + MBEDTLS_ECP_MAX_BYTES + 1));
    if (!signature) {
        return -1;
    }
    int rc;
    if (identity->kind == IDENTITY_ED25519) {
        *sig_len = 64;
        rc = identity->sign(identity->seed, data, data_len, signature);
    } else {
        rc = sign_ecdsa(identity, data, data_len, signature, sig_len);
    }
    if (rc != 0) {
        LIBSSH2_FREE(session, signature);
        return -1;
    }
    *sig = signature;
    return 0;
}

int ssh_identity_userauth(LIBSSH2_SESSION *session, const char *user, ssh_identity *identity) {
    if (identity->kind == IDENTITY_RSA) {
        return libssh2_userauth_publickey_frommemory(session, user, strlen(user), NULL, 0, identity->rsa_pem,
                                                     strlen(identity->rsa_pem), NULL);
    }
    void *abstract = identity;
    return libssh2_userauth_publickey(session, user, identity->public_blob, identity->public_blob_len,
                                      sign_with_identity, &abstract);
}
