#include <dlfcn.h>
#include <jni.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define BP_ERR_INTERNAL (-10)
#define BP_NO_DEADLINE UINT64_MAX

typedef uint32_t (*fn_bp_version)(void);
typedef int32_t (*fn_blood_thread_enter)(void);
typedef void (*fn_blood_thread_leave)(void);
typedef int32_t (*fn_blood_last_trap_code)(void);

typedef uint64_t (*fn_bp_ep_new)(
    const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, uint64_t, uint64_t);
typedef int32_t (*fn_bp_ep_free)(uint64_t);
typedef int32_t (*fn_bp_ep_identity)(uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_ep_reseed)(uint64_t, const uint8_t *, size_t);
typedef int32_t (*fn_bp_ep_set_relays)(uint64_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_set_local_addrs)(
    uint64_t, const uint8_t *, size_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_refresh_network)(uint64_t, uint32_t, uint64_t);
typedef int32_t (*fn_bp_ep_on_udp)(
    uint64_t, const uint8_t *, size_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_on_ws_open)(uint64_t, uint32_t, uint64_t);
typedef int32_t (*fn_bp_ep_on_ws_text)(uint64_t, uint32_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_on_ws_bin)(uint64_t, uint32_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_on_ws_closed)(
    uint64_t, uint32_t, uint16_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_connect)(
    uint64_t, const uint8_t *, size_t, const uint8_t *, size_t,
    const uint8_t *, size_t, const uint8_t *, size_t,
    uint64_t, uint64_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_ep_disconnect)(uint64_t, uint64_t, uint8_t, uint32_t, uint64_t);
typedef int32_t (*fn_bp_ep_conn_describe)(uint64_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_ep_stream_open)(uint64_t, uint64_t);
typedef int32_t (*fn_bp_ep_stream_send)(
    uint64_t, uint64_t, uint16_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_ep_stream_close)(uint64_t, uint64_t, uint16_t, uint64_t);
typedef int32_t (*fn_bp_ep_stream_reset)(uint64_t, uint64_t, uint16_t, uint16_t, uint64_t);
typedef int32_t (*fn_bp_ep_stream_credit)(uint64_t, uint64_t, uint16_t, uint64_t, uint64_t);
typedef int32_t (*fn_bp_ep_pair_lookup)(
    uint64_t, const uint8_t *, size_t, uint64_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_ep_pair_start)(
    uint64_t, const uint8_t *, size_t, const uint8_t *, size_t,
    const uint8_t *, size_t, const uint8_t *, size_t,
    uint64_t, uint64_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_ep_pair_cancel)(uint64_t, uint64_t, uint64_t);
typedef int32_t (*fn_bp_ep_tick)(uint64_t, uint64_t);
typedef int32_t (*fn_bp_ep_poll)(uint64_t, uint8_t *, size_t);
typedef uint64_t (*fn_bp_ep_next_deadline_ns)(uint64_t);

typedef int32_t (*fn_bp_pair_token_parse)(const uint8_t *, size_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_pair_token_derive)(const uint8_t *, size_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_pair_record_verify)(
    uint8_t, const uint8_t *, size_t, uint64_t, uint8_t,
    const uint8_t *, size_t, const uint8_t *, size_t);
typedef int32_t (*fn_bp_pair_joiner_start)(
    const uint8_t *, size_t, const uint8_t *, size_t,
    const uint8_t *, size_t, const uint8_t *, size_t,
    const uint8_t *, size_t, const uint8_t *, size_t,
    uint8_t *, size_t);
typedef int32_t (*fn_bp_pair_joiner_finish)(
    uint64_t, const uint8_t *, size_t, const uint8_t *, size_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_pair_joiner_free)(uint64_t);

static struct {
    void *handle;
    fn_bp_version bp_version;
    fn_blood_thread_enter blood_thread_enter;
    fn_blood_thread_leave blood_thread_leave;
    fn_blood_last_trap_code blood_last_trap_code;
    fn_bp_ep_new bp_ep_new;
    fn_bp_ep_free bp_ep_free;
    fn_bp_ep_identity bp_ep_identity;
    fn_bp_ep_reseed bp_ep_reseed;
    fn_bp_ep_set_relays bp_ep_set_relays;
    fn_bp_ep_set_local_addrs bp_ep_set_local_addrs;
    fn_bp_ep_refresh_network bp_ep_refresh_network;
    fn_bp_ep_on_udp bp_ep_on_udp;
    fn_bp_ep_on_ws_open bp_ep_on_ws_open;
    fn_bp_ep_on_ws_text bp_ep_on_ws_text;
    fn_bp_ep_on_ws_bin bp_ep_on_ws_bin;
    fn_bp_ep_on_ws_closed bp_ep_on_ws_closed;
    fn_bp_ep_connect bp_ep_connect;
    fn_bp_ep_disconnect bp_ep_disconnect;
    fn_bp_ep_conn_describe bp_ep_conn_describe;
    fn_bp_ep_stream_open bp_ep_stream_open;
    fn_bp_ep_stream_send bp_ep_stream_send;
    fn_bp_ep_stream_close bp_ep_stream_close;
    fn_bp_ep_stream_reset bp_ep_stream_reset;
    fn_bp_ep_stream_credit bp_ep_stream_credit;
    fn_bp_ep_pair_lookup bp_ep_pair_lookup;
    fn_bp_ep_pair_start bp_ep_pair_start;
    fn_bp_ep_pair_cancel bp_ep_pair_cancel;
    fn_bp_ep_tick bp_ep_tick;
    fn_bp_ep_poll bp_ep_poll;
    fn_bp_ep_next_deadline_ns bp_ep_next_deadline_ns;
    fn_bp_pair_token_parse bp_pair_token_parse;
    fn_bp_pair_token_derive bp_pair_token_derive;
    fn_bp_pair_record_verify bp_pair_record_verify;
    fn_bp_pair_joiner_start bp_pair_joiner_start;
    fn_bp_pair_joiner_finish bp_pair_joiner_finish;
    fn_bp_pair_joiner_free bp_pair_joiner_free;
} g_lib;

static pthread_mutex_t g_init_mutex = PTHREAD_MUTEX_INITIALIZER;
static bool g_initialized = false;
static jint g_init_result = -1;
static pthread_key_t g_thread_key;
static int g_thread_marker = 1;

static void on_thread_exit(void *value) {
    (void)value;
    if (g_lib.blood_thread_leave != NULL) {
        g_lib.blood_thread_leave();
    }
}

static inline bool ensure_thread_entered(void) {
    if (pthread_getspecific(g_thread_key) != NULL) {
        return true;
    }
    if (g_lib.blood_thread_enter == NULL || g_lib.blood_thread_enter() != 0) {
        return false;
    }
    (void)pthread_setspecific(g_thread_key, &g_thread_marker);
    return true;
}

static inline jint guard_trap(int32_t rc) {
    if (g_lib.blood_last_trap_code() != 0) {
        return (jint)BP_ERR_INTERNAL;
    }
    return (jint)rc;
}

static inline void wipe_mem(void *ptr, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    for (size_t i = 0; i < len; i++) {
        p[i] = 0;
    }
}

static bool load_sym(void *handle, const char *name, void *slot) {
    void *sym = dlsym(handle, name);
    if (sym == NULL) {
        return false;
    }
    memcpy(slot, &sym, sizeof(sym));
    return true;
}

static inline const uint8_t *acquire_in(
    JNIEnv *env, jbyteArray arr, jbyte **raw, size_t *len, jboolean *is_copy, bool *ok) {
    *raw = NULL;
    *len = 0;
    if (is_copy != NULL) {
        *is_copy = JNI_FALSE;
    }
    if (!*ok || arr == NULL) {
        return NULL;
    }
    jsize n = (*env)->GetArrayLength(env, arr);
    if (n <= 0) {
        return NULL;
    }
    jbyte *ptr = (*env)->GetByteArrayElements(env, arr, is_copy);
    if (ptr == NULL || (*env)->ExceptionCheck(env)) {
        if (ptr != NULL) {
            (*env)->ReleaseByteArrayElements(env, arr, ptr, JNI_ABORT);
        }
        *ok = false;
        return NULL;
    }
    *raw = ptr;
    *len = (size_t)n;
    return (const uint8_t *)ptr;
}

static inline void release_in(JNIEnv *env, jbyteArray arr, jbyte *raw) {
    if (arr != NULL && raw != NULL) {
        (*env)->ReleaseByteArrayElements(env, arr, raw, JNI_ABORT);
    }
}

static inline void release_secret_in(
    JNIEnv *env, jbyteArray arr, jbyte *raw, size_t len, jboolean is_copy) {
    if (arr != NULL && raw != NULL) {
        if (is_copy == JNI_TRUE && len > 0) {
            wipe_mem(raw, len);
        }
        (*env)->ReleaseByteArrayElements(env, arr, raw, JNI_ABORT);
    }
}

static inline uint8_t *acquire_out(
    JNIEnv *env, jbyteArray arr, jbyte **raw, size_t *len, bool *ok) {
    *raw = NULL;
    *len = 0;
    if (!*ok || arr == NULL) {
        return NULL;
    }
    jsize n = (*env)->GetArrayLength(env, arr);
    if (n <= 0) {
        return NULL;
    }
    jbyte *ptr = (*env)->GetByteArrayElements(env, arr, NULL);
    if (ptr == NULL || (*env)->ExceptionCheck(env)) {
        if (ptr != NULL) {
            (*env)->ReleaseByteArrayElements(env, arr, ptr, JNI_ABORT);
        }
        *ok = false;
        return NULL;
    }
    *raw = ptr;
    *len = (size_t)n;
    return (uint8_t *)ptr;
}

static inline void release_out(JNIEnv *env, jbyteArray arr, jbyte *raw, bool commit) {
    if (arr != NULL && raw != NULL) {
        (*env)->ReleaseByteArrayElements(env, arr, raw, commit ? 0 : JNI_ABORT);
    }
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_nativeInit(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
    pthread_mutex_lock(&g_init_mutex);
    if (g_initialized) {
        jint cached = g_init_result;
        pthread_mutex_unlock(&g_init_mutex);
        return cached;
    }

    void *handle = dlopen("libblood_p2p-android-arm64.so", RTLD_NOW | RTLD_LOCAL);
    if (handle == NULL) {
        g_init_result = -1;
        g_initialized = true;
        pthread_mutex_unlock(&g_init_mutex);
        return -1;
    }

    bool ok =
        load_sym(handle, "bp_version", &g_lib.bp_version) &&
        load_sym(handle, "blood_thread_enter", &g_lib.blood_thread_enter) &&
        load_sym(handle, "blood_thread_leave", &g_lib.blood_thread_leave) &&
        load_sym(handle, "blood_last_trap_code", &g_lib.blood_last_trap_code) &&
        load_sym(handle, "bp_ep_new", &g_lib.bp_ep_new) &&
        load_sym(handle, "bp_ep_free", &g_lib.bp_ep_free) &&
        load_sym(handle, "bp_ep_identity", &g_lib.bp_ep_identity) &&
        load_sym(handle, "bp_ep_reseed", &g_lib.bp_ep_reseed) &&
        load_sym(handle, "bp_ep_set_relays", &g_lib.bp_ep_set_relays) &&
        load_sym(handle, "bp_ep_set_local_addrs", &g_lib.bp_ep_set_local_addrs) &&
        load_sym(handle, "bp_ep_refresh_network", &g_lib.bp_ep_refresh_network) &&
        load_sym(handle, "bp_ep_on_udp", &g_lib.bp_ep_on_udp) &&
        load_sym(handle, "bp_ep_on_ws_open", &g_lib.bp_ep_on_ws_open) &&
        load_sym(handle, "bp_ep_on_ws_text", &g_lib.bp_ep_on_ws_text) &&
        load_sym(handle, "bp_ep_on_ws_bin", &g_lib.bp_ep_on_ws_bin) &&
        load_sym(handle, "bp_ep_on_ws_closed", &g_lib.bp_ep_on_ws_closed) &&
        load_sym(handle, "bp_ep_connect", &g_lib.bp_ep_connect) &&
        load_sym(handle, "bp_ep_disconnect", &g_lib.bp_ep_disconnect) &&
        load_sym(handle, "bp_ep_conn_describe", &g_lib.bp_ep_conn_describe) &&
        load_sym(handle, "bp_ep_stream_open", &g_lib.bp_ep_stream_open) &&
        load_sym(handle, "bp_ep_stream_send", &g_lib.bp_ep_stream_send) &&
        load_sym(handle, "bp_ep_stream_close", &g_lib.bp_ep_stream_close) &&
        load_sym(handle, "bp_ep_stream_reset", &g_lib.bp_ep_stream_reset) &&
        load_sym(handle, "bp_ep_stream_credit", &g_lib.bp_ep_stream_credit) &&
        load_sym(handle, "bp_ep_pair_lookup", &g_lib.bp_ep_pair_lookup) &&
        load_sym(handle, "bp_ep_pair_start", &g_lib.bp_ep_pair_start) &&
        load_sym(handle, "bp_ep_pair_cancel", &g_lib.bp_ep_pair_cancel) &&
        load_sym(handle, "bp_ep_tick", &g_lib.bp_ep_tick) &&
        load_sym(handle, "bp_ep_poll", &g_lib.bp_ep_poll) &&
        load_sym(handle, "bp_ep_next_deadline_ns", &g_lib.bp_ep_next_deadline_ns) &&
        load_sym(handle, "bp_pair_token_parse", &g_lib.bp_pair_token_parse) &&
        load_sym(handle, "bp_pair_token_derive", &g_lib.bp_pair_token_derive) &&
        load_sym(handle, "bp_pair_record_verify", &g_lib.bp_pair_record_verify) &&
        load_sym(handle, "bp_pair_joiner_start", &g_lib.bp_pair_joiner_start) &&
        load_sym(handle, "bp_pair_joiner_finish", &g_lib.bp_pair_joiner_finish) &&
        load_sym(handle, "bp_pair_joiner_free", &g_lib.bp_pair_joiner_free);

    if (!ok) {
        g_init_result = -2;
        g_initialized = true;
        pthread_mutex_unlock(&g_init_mutex);
        return -2;
    }

    if (pthread_key_create(&g_thread_key, on_thread_exit) != 0) {
        g_init_result = -3;
        g_initialized = true;
        pthread_mutex_unlock(&g_init_mutex);
        return -3;
    }

    g_lib.handle = handle;
    if (!ensure_thread_entered()) {
        g_init_result = -4;
        g_initialized = true;
        pthread_mutex_unlock(&g_init_mutex);
        return -4;
    }
    uint32_t ver = g_lib.bp_version();
    if (g_lib.blood_last_trap_code() != 0) {
        g_init_result = -5;
    } else {
        g_init_result = (jint)ver;
    }
    g_initialized = true;
    pthread_mutex_unlock(&g_init_mutex);
    return g_init_result;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_lastTrapCode(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
    if (g_lib.blood_last_trap_code == NULL) return 0;
    return (jint)g_lib.blood_last_trap_code();
}

JNIEXPORT jlong JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epNew(
    JNIEnv *env, jclass clazz,
    jbyteArray seed, jbyteArray rand_seed, jbyteArray cfg_tlv,
    jlong now_secs, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return 0;
    jbyte *sr, *rr, *cr;
    size_t sl, rl, cl;
    jboolean sc, rc_copy;
    bool ok = true;
    const uint8_t *sp = acquire_in(env, seed, &sr, &sl, &sc, &ok);
    const uint8_t *rp = acquire_in(env, rand_seed, &rr, &rl, &rc_copy, &ok);
    const uint8_t *cp = acquire_in(env, cfg_tlv, &cr, &cl, NULL, &ok);
    uint64_t h = ok ? g_lib.bp_ep_new(sp, sl, rp, rl, cp, cl, (uint64_t)now_secs, (uint64_t)now_ns) : 0;
    if (ok && g_lib.blood_last_trap_code() != 0) h = 0;
    release_secret_in(env, seed, sr, sl, sc);
    release_secret_in(env, rand_seed, rr, rl, rc_copy);
    release_in(env, cfg_tlv, cr);
    return (jlong)h;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epFree(JNIEnv *env, jclass clazz, jlong ep) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_free((uint64_t)ep));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epIdentity(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *oraw;
    size_t olen;
    bool ok = true;
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_identity((uint64_t)ep, op, olen)) : BP_ERR_INTERNAL;
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epReseed(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray entropy) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *er;
    size_t el;
    jboolean ec;
    bool ok = true;
    const uint8_t *ep_ptr = acquire_in(env, entropy, &er, &el, &ec, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_reseed((uint64_t)ep, ep_ptr, el)) : BP_ERR_INTERNAL;
    release_secret_in(env, entropy, er, el, ec);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epSetRelays(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray urls, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *ur;
    size_t ul;
    bool ok = true;
    const uint8_t *up = acquire_in(env, urls, &ur, &ul, NULL, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_set_relays((uint64_t)ep, up, ul, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, urls, ur);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epSetLocalAddrs(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray addrs, jbyteArray stun_addr, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *ar, *sr;
    size_t al, sl;
    bool ok = true;
    const uint8_t *ap = acquire_in(env, addrs, &ar, &al, NULL, &ok);
    const uint8_t *sp = acquire_in(env, stun_addr, &sr, &sl, NULL, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_set_local_addrs((uint64_t)ep, ap, al, sp, sl, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, addrs, ar);
    release_in(env, stun_addr, sr);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epRefreshNetwork(
    JNIEnv *env, jclass clazz, jlong ep, jboolean reconnect_relay, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_refresh_network(
        (uint64_t)ep, reconnect_relay == JNI_TRUE ? 1u : 0u, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epOnUdp(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray from_addr,
    jbyteArray data, jint data_len, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *fr, *dr;
    size_t fl, dl;
    bool ok = true;
    const uint8_t *fp = acquire_in(env, from_addr, &fr, &fl, NULL, &ok);
    const uint8_t *dp = acquire_in(env, data, &dr, &dl, NULL, &ok);
    size_t use_len = (data_len > 0 && (size_t)data_len <= dl) ? (size_t)data_len : 0;
    jint rc = ok ? guard_trap(g_lib.bp_ep_on_udp((uint64_t)ep, fp, fl, dp, use_len, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, from_addr, fr);
    release_in(env, data, dr);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epOnWsOpen(
    JNIEnv *env, jclass clazz, jlong ep, jint relay_idx, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_on_ws_open((uint64_t)ep, (uint32_t)relay_idx, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epOnWsText(
    JNIEnv *env, jclass clazz, jlong ep, jint relay_idx, jbyteArray text, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *tr;
    size_t tl;
    bool ok = true;
    const uint8_t *tp = acquire_in(env, text, &tr, &tl, NULL, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_on_ws_text((uint64_t)ep, (uint32_t)relay_idx, tp, tl, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, text, tr);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epOnWsBin(
    JNIEnv *env, jclass clazz, jlong ep, jint relay_idx, jbyteArray data, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *dr;
    size_t dl;
    bool ok = true;
    const uint8_t *dp = acquire_in(env, data, &dr, &dl, NULL, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_on_ws_bin((uint64_t)ep, (uint32_t)relay_idx, dp, dl, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, data, dr);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epOnWsClosed(
    JNIEnv *env, jclass clazz, jlong ep, jint relay_idx, jint code, jbyteArray reason, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *rr;
    size_t rl;
    bool ok = true;
    const uint8_t *rp = acquire_in(env, reason, &rr, &rl, NULL, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_on_ws_closed(
        (uint64_t)ep, (uint32_t)relay_idx, (uint16_t)code, rp, rl, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, reason, rr);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epConnect(
    JNIEnv *env, jclass clazz, jlong ep,
    jbyteArray peer_id, jbyteArray protocol, jbyteArray expected_peer_id, jbyteArray cfg_tlv,
    jlong timeout_ms, jlong now_secs, jlong now_ns, jbyteArray out_conn_id) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *pr, *prr, *er, *cr, *oraw;
    size_t pl, prl, el, cl, olen;
    bool ok = true;
    const uint8_t *pp = acquire_in(env, peer_id, &pr, &pl, NULL, &ok);
    const uint8_t *prp = acquire_in(env, protocol, &prr, &prl, NULL, &ok);
    const uint8_t *ep_ptr = acquire_in(env, expected_peer_id, &er, &el, NULL, &ok);
    const uint8_t *cp = acquire_in(env, cfg_tlv, &cr, &cl, NULL, &ok);
    uint8_t *op = acquire_out(env, out_conn_id, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_connect(
        (uint64_t)ep, pp, pl, prp, prl, ep_ptr, el, cp, cl,
        (uint64_t)timeout_ms, (uint64_t)now_secs, (uint64_t)now_ns, op, olen)) : BP_ERR_INTERNAL;
    release_in(env, peer_id, pr);
    release_in(env, protocol, prr);
    release_in(env, expected_peer_id, er);
    release_in(env, cfg_tlv, cr);
    release_out(env, out_conn_id, oraw, rc >= 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epDisconnect(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id, jint reason_code, jboolean abort, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_disconnect(
        (uint64_t)ep, (uint64_t)conn_id, (uint8_t)reason_code,
        abort == JNI_TRUE ? 1u : 0u, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epConnDescribe(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *oraw;
    size_t olen;
    bool ok = true;
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_conn_describe((uint64_t)ep, (uint64_t)conn_id, op, olen)) : BP_ERR_INTERNAL;
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epStreamOpen(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_stream_open((uint64_t)ep, (uint64_t)conn_id));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epStreamSend(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id, jint stream_id, jbyteArray data, jlong now_ns) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *dr;
    size_t dl;
    bool ok = true;
    const uint8_t *dp = acquire_in(env, data, &dr, &dl, NULL, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_stream_send(
        (uint64_t)ep, (uint64_t)conn_id, (uint16_t)stream_id, dp, dl, (uint64_t)now_ns)) : BP_ERR_INTERNAL;
    release_in(env, data, dr);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epStreamClose(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id, jint stream_id, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_stream_close(
        (uint64_t)ep, (uint64_t)conn_id, (uint16_t)stream_id, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epStreamReset(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id, jint stream_id, jint code, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_stream_reset(
        (uint64_t)ep, (uint64_t)conn_id, (uint16_t)stream_id, (uint16_t)code, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epStreamCredit(
    JNIEnv *env, jclass clazz, jlong ep, jlong conn_id, jint stream_id, jlong bytes, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_stream_credit(
        (uint64_t)ep, (uint64_t)conn_id, (uint16_t)stream_id, (uint64_t)bytes, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epPairLookup(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray lookup_id,
    jlong timeout_ms, jlong now_ns, jbyteArray out_op_id) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *lr, *oraw;
    size_t ll, olen;
    bool ok = true;
    const uint8_t *lp = acquire_in(env, lookup_id, &lr, &ll, NULL, &ok);
    uint8_t *op = acquire_out(env, out_op_id, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_pair_lookup(
        (uint64_t)ep, lp, ll, (uint64_t)timeout_ms, (uint64_t)now_ns, op, olen)) : BP_ERR_INTERNAL;
    release_in(env, lookup_id, lr);
    release_out(env, out_op_id, oraw, rc == 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epPairStart(
    JNIEnv *env, jclass clazz, jlong ep,
    jbyteArray token, jbyteArray role, jbyteArray name, jbyteArray platform,
    jlong timeout_ms, jlong now_secs, jlong now_ns, jbyteArray out_op_id) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *tr, *rr, *nr, *pr, *oraw;
    size_t tl, rl, nl, pl, olen;
    jboolean tc;
    bool ok = true;
    const uint8_t *tp = acquire_in(env, token, &tr, &tl, &tc, &ok);
    const uint8_t *rp = acquire_in(env, role, &rr, &rl, NULL, &ok);
    const uint8_t *np = acquire_in(env, name, &nr, &nl, NULL, &ok);
    const uint8_t *pp = acquire_in(env, platform, &pr, &pl, NULL, &ok);
    uint8_t *op = acquire_out(env, out_op_id, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_pair_start(
        (uint64_t)ep, tp, tl, rp, rl, np, nl, pp, pl,
        (uint64_t)timeout_ms, (uint64_t)now_secs, (uint64_t)now_ns, op, olen)) : BP_ERR_INTERNAL;
    release_secret_in(env, token, tr, tl, tc);
    release_in(env, role, rr);
    release_in(env, name, nr);
    release_in(env, platform, pr);
    release_out(env, out_op_id, oraw, rc == 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epPairCancel(
    JNIEnv *env, jclass clazz, jlong ep, jlong op_id, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_pair_cancel((uint64_t)ep, (uint64_t)op_id, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epTick(
    JNIEnv *env, jclass clazz, jlong ep, jlong now_ns) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_ep_tick((uint64_t)ep, (uint64_t)now_ns));
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epPoll(
    JNIEnv *env, jclass clazz, jlong ep, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *oraw;
    size_t olen;
    bool ok = true;
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_ep_poll((uint64_t)ep, op, olen)) : BP_ERR_INTERNAL;
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jlong JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_epNextDeadlineNs(
    JNIEnv *env, jclass clazz, jlong ep) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return (jlong)BP_NO_DEADLINE;
    uint64_t dl = g_lib.bp_ep_next_deadline_ns((uint64_t)ep);
    if (g_lib.blood_last_trap_code() != 0) return (jlong)BP_NO_DEADLINE;
    return (jlong)dl;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_pairTokenParse(
    JNIEnv *env, jclass clazz, jbyteArray input, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *ir, *oraw;
    size_t il, olen;
    jboolean ic;
    bool ok = true;
    const uint8_t *ip = acquire_in(env, input, &ir, &il, &ic, &ok);
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_pair_token_parse(ip, il, op, olen)) : BP_ERR_INTERNAL;
    release_secret_in(env, input, ir, il, ic);
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_pairTokenDerive(
    JNIEnv *env, jclass clazz, jbyteArray token, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *tr, *oraw;
    size_t tl, olen;
    jboolean tc;
    bool ok = true;
    const uint8_t *tp = acquire_in(env, token, &tr, &tl, &tc, &ok);
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_pair_token_derive(tp, tl, op, olen)) : BP_ERR_INTERNAL;
    release_secret_in(env, token, tr, tl, tc);
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_pairRecordVerify(
    JNIEnv *env, jclass clazz, jint sig_alg, jbyteArray lookup_pub, jlong seq,
    jint status, jbyteArray host_peer_id, jbyteArray sig) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *lr, *hr, *sr;
    size_t ll, hl, sl;
    bool ok = true;
    const uint8_t *lp = acquire_in(env, lookup_pub, &lr, &ll, NULL, &ok);
    const uint8_t *hp = acquire_in(env, host_peer_id, &hr, &hl, NULL, &ok);
    const uint8_t *sp = acquire_in(env, sig, &sr, &sl, NULL, &ok);
    int32_t rc = ok ? g_lib.bp_pair_record_verify(
        (uint8_t)sig_alg, lp, ll, (uint64_t)seq, (uint8_t)status, hp, hl, sp, sl) : BP_ERR_INTERNAL;
    release_in(env, lookup_pub, lr);
    release_in(env, host_peer_id, hr);
    release_in(env, sig, sr);
    if (!ok || g_lib.blood_last_trap_code() != 0 || rc == 0) return BP_ERR_INTERNAL;
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_pairJoinerStart(
    JNIEnv *env, jclass clazz,
    jbyteArray keys, jbyteArray client_seed, jbyteArray role, jbyteArray name,
    jbyteArray platform, jbyteArray rand64, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *kr, *sr, *rr, *nr, *pr, *r64r, *oraw;
    size_t kl, sl, rl, nl, pl, r64l, olen;
    jboolean kc, sc, r64c;
    bool ok = true;
    const uint8_t *kp = acquire_in(env, keys, &kr, &kl, &kc, &ok);
    const uint8_t *sp = acquire_in(env, client_seed, &sr, &sl, &sc, &ok);
    const uint8_t *rp = acquire_in(env, role, &rr, &rl, NULL, &ok);
    const uint8_t *np = acquire_in(env, name, &nr, &nl, NULL, &ok);
    const uint8_t *pp = acquire_in(env, platform, &pr, &pl, NULL, &ok);
    const uint8_t *r64p = acquire_in(env, rand64, &r64r, &r64l, &r64c, &ok);
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_pair_joiner_start(
        kp, kl, sp, sl, rp, rl, np, nl, pp, pl, r64p, r64l, op, olen)) : BP_ERR_INTERNAL;
    release_secret_in(env, keys, kr, kl, kc);
    release_secret_in(env, client_seed, sr, sl, sc);
    release_in(env, role, rr);
    release_in(env, name, nr);
    release_in(env, platform, pr);
    release_secret_in(env, rand64, r64r, r64l, r64c);
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_pairJoinerFinish(
    JNIEnv *env, jclass clazz, jlong joiner,
    jbyteArray resp_frame, jbyteArray expected_host_peer_id, jbyteArray out) {
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    jbyte *rr, *hr, *oraw;
    size_t rl, hl, olen;
    bool ok = true;
    const uint8_t *rp = acquire_in(env, resp_frame, &rr, &rl, NULL, &ok);
    const uint8_t *hp = acquire_in(env, expected_host_peer_id, &hr, &hl, NULL, &ok);
    uint8_t *op = acquire_out(env, out, &oraw, &olen, &ok);
    jint rc = ok ? guard_trap(g_lib.bp_pair_joiner_finish((uint64_t)joiner, rp, rl, hp, hl, op, olen)) : BP_ERR_INTERNAL;
    release_in(env, resp_frame, rr);
    release_in(env, expected_host_peer_id, hr);
    release_out(env, out, oraw, rc > 0);
    return rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_pairJoinerFree(JNIEnv *env, jclass clazz, jlong joiner) {
    (void)env;
    (void)clazz;
    if (!ensure_thread_entered()) return BP_ERR_INTERNAL;
    return guard_trap(g_lib.bp_pair_joiner_free((uint64_t)joiner));
}
