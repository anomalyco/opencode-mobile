#include <dlfcn.h>
#include <jni.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef uint32_t (*fn_bp_version)(void);
typedef int32_t (*fn_blood_thread_enter)(void);
typedef void (*fn_blood_thread_leave)(void);
typedef uint64_t (*fn_bp_engine_new)(uint32_t);
typedef int32_t (*fn_bp_engine_free)(uint64_t);
typedef uint64_t (*fn_bp_conn_new_ex)(
    uint64_t, uint32_t, uint32_t,
    const uint8_t *, size_t,
    const uint8_t *, size_t,
    const uint8_t *, size_t,
    uint64_t, uint64_t);
typedef int32_t (*fn_bp_conn_free)(uint64_t, uint64_t);
typedef int32_t (*fn_bp_conn_add_candidate_ex)(
    uint64_t, uint64_t,
    const uint8_t *, size_t, uint16_t, uint8_t,
    const uint8_t *, size_t, uint16_t, uint64_t);
typedef int32_t (*fn_bp_conn_create_offer)(uint64_t, uint64_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_conn_on_offer)(
    uint64_t, uint64_t, const uint8_t *, size_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_conn_on_answer)(uint64_t, uint64_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_conn_on_remote_candidate)(
    uint64_t, uint64_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_conn_on_network_change)(
    uint64_t, uint64_t,
    const uint8_t *, size_t,
    const uint8_t *, size_t,
    uint64_t, uint64_t,
    uint8_t *, size_t);
typedef int32_t (*fn_bp_conn_set_relay_ready)(uint64_t, uint64_t, uint32_t, uint64_t);
typedef int32_t (*fn_bp_conn_on_udp_v4)(
    uint64_t, uint64_t, uint32_t, uint16_t, uint32_t, uint16_t,
    const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_conn_on_udp_v6)(
    uint64_t, uint64_t,
    const uint8_t *, size_t, uint16_t,
    const uint8_t *, size_t, uint16_t,
    const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_conn_on_relay)(uint64_t, uint64_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_conn_open_stream)(uint64_t, uint64_t);
typedef int32_t (*fn_bp_conn_close_stream)(uint64_t, uint64_t, uint16_t, uint64_t);
typedef int32_t (*fn_bp_conn_reset_stream)(uint64_t, uint64_t, uint16_t, uint16_t, uint64_t);
typedef int32_t (*fn_bp_conn_stream_rx_consumed)(
    uint64_t, uint64_t, uint16_t, uint64_t, uint64_t);
typedef int32_t (*fn_bp_conn_send)(
    uint64_t, uint64_t, uint16_t, const uint8_t *, size_t, uint64_t);
typedef int32_t (*fn_bp_conn_poll_batch)(uint64_t, uint64_t, uint8_t *, size_t);
typedef int32_t (*fn_bp_conn_on_timer)(uint64_t, uint64_t, uint64_t);
typedef uint64_t (*fn_bp_conn_next_deadline_ns)(uint64_t, uint64_t);
typedef int32_t (*fn_bp_conn_close)(uint64_t, uint64_t, uint64_t);
typedef int32_t (*fn_bp_conn_abort)(uint64_t, uint64_t, uint8_t);
typedef int32_t (*fn_bp_conn_describe)(uint64_t, uint64_t, uint8_t *, size_t);

static struct {
    void *handle;
    fn_bp_version bp_version;
    fn_blood_thread_enter blood_thread_enter;
    fn_blood_thread_leave blood_thread_leave;
    fn_bp_engine_new bp_engine_new;
    fn_bp_engine_free bp_engine_free;
    fn_bp_conn_new_ex bp_conn_new_ex;
    fn_bp_conn_free bp_conn_free;
    fn_bp_conn_add_candidate_ex bp_conn_add_candidate_ex;
    fn_bp_conn_create_offer bp_conn_create_offer;
    fn_bp_conn_on_offer bp_conn_on_offer;
    fn_bp_conn_on_answer bp_conn_on_answer;
    fn_bp_conn_on_remote_candidate bp_conn_on_remote_candidate;
    fn_bp_conn_on_network_change bp_conn_on_network_change;
    fn_bp_conn_set_relay_ready bp_conn_set_relay_ready;
    fn_bp_conn_on_udp_v4 bp_conn_on_udp_v4;
    fn_bp_conn_on_udp_v6 bp_conn_on_udp_v6;
    fn_bp_conn_on_relay bp_conn_on_relay;
    fn_bp_conn_open_stream bp_conn_open_stream;
    fn_bp_conn_close_stream bp_conn_close_stream;
    fn_bp_conn_reset_stream bp_conn_reset_stream;
    fn_bp_conn_stream_rx_consumed bp_conn_stream_rx_consumed;
    fn_bp_conn_send bp_conn_send;
    fn_bp_conn_poll_batch bp_conn_poll_batch;
    fn_bp_conn_on_timer bp_conn_on_timer;
    fn_bp_conn_next_deadline_ns bp_conn_next_deadline_ns;
    fn_bp_conn_close bp_conn_close;
    fn_bp_conn_abort bp_conn_abort;
    fn_bp_conn_describe bp_conn_describe;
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

static inline void ensure_thread_entered(void) {
    if (pthread_getspecific(g_thread_key) == NULL) {
        g_lib.blood_thread_enter();
        pthread_setspecific(g_thread_key, &g_thread_marker);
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
    JNIEnv *env, jbyteArray arr, jbyte **raw, size_t *len, jboolean *is_copy) {
    *raw = NULL;
    *len = 0;
    if (is_copy != NULL) {
        *is_copy = JNI_FALSE;
    }
    if (arr == NULL) {
        return NULL;
    }
    jsize n = (*env)->GetArrayLength(env, arr);
    if (n <= 0) {
        return NULL;
    }
    jbyte *ptr = (*env)->GetByteArrayElements(env, arr, is_copy);
    if (ptr == NULL) {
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

static inline uint8_t *acquire_out(JNIEnv *env, jbyteArray arr, jbyte **raw, size_t *len) {
    *raw = NULL;
    *len = 0;
    if (arr == NULL) {
        return NULL;
    }
    jsize n = (*env)->GetArrayLength(env, arr);
    if (n <= 0) {
        return NULL;
    }
    jbyte *ptr = (*env)->GetByteArrayElements(env, arr, NULL);
    if (ptr == NULL) {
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
        load_sym(handle, "bp_engine_new", &g_lib.bp_engine_new) &&
        load_sym(handle, "bp_engine_free", &g_lib.bp_engine_free) &&
        load_sym(handle, "bp_conn_new_ex", &g_lib.bp_conn_new_ex) &&
        load_sym(handle, "bp_conn_free", &g_lib.bp_conn_free) &&
        load_sym(handle, "bp_conn_add_candidate_ex", &g_lib.bp_conn_add_candidate_ex) &&
        load_sym(handle, "bp_conn_create_offer", &g_lib.bp_conn_create_offer) &&
        load_sym(handle, "bp_conn_on_offer", &g_lib.bp_conn_on_offer) &&
        load_sym(handle, "bp_conn_on_answer", &g_lib.bp_conn_on_answer) &&
        load_sym(handle, "bp_conn_on_remote_candidate", &g_lib.bp_conn_on_remote_candidate) &&
        load_sym(handle, "bp_conn_on_network_change", &g_lib.bp_conn_on_network_change) &&
        load_sym(handle, "bp_conn_set_relay_ready", &g_lib.bp_conn_set_relay_ready) &&
        load_sym(handle, "bp_conn_on_udp_v4", &g_lib.bp_conn_on_udp_v4) &&
        load_sym(handle, "bp_conn_on_udp_v6", &g_lib.bp_conn_on_udp_v6) &&
        load_sym(handle, "bp_conn_on_relay", &g_lib.bp_conn_on_relay) &&
        load_sym(handle, "bp_conn_open_stream", &g_lib.bp_conn_open_stream) &&
        load_sym(handle, "bp_conn_close_stream", &g_lib.bp_conn_close_stream) &&
        load_sym(handle, "bp_conn_reset_stream", &g_lib.bp_conn_reset_stream) &&
        load_sym(handle, "bp_conn_stream_rx_consumed", &g_lib.bp_conn_stream_rx_consumed) &&
        load_sym(handle, "bp_conn_send", &g_lib.bp_conn_send) &&
        load_sym(handle, "bp_conn_poll_batch", &g_lib.bp_conn_poll_batch) &&
        load_sym(handle, "bp_conn_on_timer", &g_lib.bp_conn_on_timer) &&
        load_sym(handle, "bp_conn_next_deadline_ns", &g_lib.bp_conn_next_deadline_ns) &&
        load_sym(handle, "bp_conn_close", &g_lib.bp_conn_close) &&
        load_sym(handle, "bp_conn_abort", &g_lib.bp_conn_abort) &&
        load_sym(handle, "bp_conn_describe", &g_lib.bp_conn_describe);
    (void)load_sym(handle, "blood_thread_leave", &g_lib.blood_thread_leave);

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
    ensure_thread_entered();
    g_init_result = (jint)g_lib.bp_version();
    g_initialized = true;
    pthread_mutex_unlock(&g_init_mutex);
    return g_init_result;
}

JNIEXPORT jlong JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_engineNew(JNIEnv *env, jclass clazz, jint max_conns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jlong)g_lib.bp_engine_new((uint32_t)max_conns);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_engineFree(JNIEnv *env, jclass clazz, jlong engine) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_engine_free((uint64_t)engine);
}

JNIEXPORT jlong JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connNewEx(
    JNIEnv *env, jclass clazz,
    jlong engine, jboolean is_initiator, jboolean raw_dc,
    jbyteArray seed, jbyteArray expected_peer_key, jbyteArray cfg_tlv,
    jlong now_secs, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *seed_raw = NULL, *key_raw = NULL, *cfg_raw = NULL;
    size_t seed_len = 0, key_len = 0, cfg_len = 0;
    jboolean seed_copy = JNI_FALSE;
    const uint8_t *sp = acquire_in(env, seed, &seed_raw, &seed_len, &seed_copy);
    const uint8_t *kp = acquire_in(env, expected_peer_key, &key_raw, &key_len, NULL);
    const uint8_t *cp = acquire_in(env, cfg_tlv, &cfg_raw, &cfg_len, NULL);
    uint64_t rc = g_lib.bp_conn_new_ex(
        (uint64_t)engine,
        is_initiator == JNI_TRUE ? 1u : 0u,
        raw_dc == JNI_TRUE ? 1u : 0u,
        sp, seed_len, kp, key_len, cp, cfg_len,
        (uint64_t)now_secs, (uint64_t)now_ns);
    if (seed_copy == JNI_TRUE && seed_raw != NULL && seed_len > 0) {
        volatile uint8_t *vp = (volatile uint8_t *)seed_raw;
        for (size_t i = 0; i < seed_len; i++) {
            vp[i] = 0;
        }
    }
    release_in(env, cfg_tlv, cfg_raw);
    release_in(env, expected_peer_key, key_raw);
    release_in(env, seed, seed_raw);
    return (jlong)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connFree(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_free((uint64_t)engine, (uint64_t)conn);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connAddCandidateEx(
    JNIEnv *env, jclass clazz,
    jlong engine, jlong conn,
    jbyteArray ip, jint port, jint kind,
    jbyteArray rel_ip, jint rel_port, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *ip_raw = NULL, *rel_raw = NULL;
    size_t ip_len = 0, rel_len = 0;
    const uint8_t *ip_p = acquire_in(env, ip, &ip_raw, &ip_len, NULL);
    const uint8_t *rel_p = acquire_in(env, rel_ip, &rel_raw, &rel_len, NULL);
    int32_t rc = g_lib.bp_conn_add_candidate_ex(
        (uint64_t)engine, (uint64_t)conn,
        ip_p, ip_len, (uint16_t)port, (uint8_t)kind,
        rel_p, rel_len, (uint16_t)rel_port, (uint64_t)now_ns);
    release_in(env, rel_ip, rel_raw);
    release_in(env, ip, ip_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connCreateOffer(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jlong now_ns, jbyteArray out) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *out_raw = NULL;
    size_t out_len = 0;
    uint8_t *op = acquire_out(env, out, &out_raw, &out_len);
    int32_t rc = g_lib.bp_conn_create_offer((uint64_t)engine, (uint64_t)conn, (uint64_t)now_ns, op, out_len);
    release_out(env, out, out_raw, rc > 0);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnOffer(
    JNIEnv *env, jclass clazz,
    jlong engine, jlong conn, jbyteArray sdp, jlong now_ns, jbyteArray out) {
    (void)clazz;
    if (sdp != NULL && out != NULL && (*env)->IsSameObject(env, sdp, out)) {
        return -1;
    }
    ensure_thread_entered();
    jbyte *sdp_raw = NULL, *out_raw = NULL;
    size_t sdp_len = 0, out_len = 0;
    const uint8_t *sp = acquire_in(env, sdp, &sdp_raw, &sdp_len, NULL);
    uint8_t *op = acquire_out(env, out, &out_raw, &out_len);
    int32_t rc = g_lib.bp_conn_on_offer(
        (uint64_t)engine, (uint64_t)conn, sp, sdp_len, (uint64_t)now_ns, op, out_len);
    release_out(env, out, out_raw, rc > 0);
    release_in(env, sdp, sdp_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnAnswer(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jbyteArray sdp, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *sdp_raw = NULL;
    size_t sdp_len = 0;
    const uint8_t *sp = acquire_in(env, sdp, &sdp_raw, &sdp_len, NULL);
    int32_t rc = g_lib.bp_conn_on_answer((uint64_t)engine, (uint64_t)conn, sp, sdp_len, (uint64_t)now_ns);
    release_in(env, sdp, sdp_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnRemoteCandidate(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jbyteArray cand, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *cand_raw = NULL;
    size_t cand_len = 0;
    const uint8_t *cp = acquire_in(env, cand, &cand_raw, &cand_len, NULL);
    int32_t rc = g_lib.bp_conn_on_remote_candidate(
        (uint64_t)engine, (uint64_t)conn, cp, cand_len, (uint64_t)now_ns);
    release_in(env, cand, cand_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnNetworkChange(
    JNIEnv *env, jclass clazz,
    jlong engine, jlong conn,
    jbyteArray ufrag, jbyteArray pwd, jlong tie, jlong now_ns, jbyteArray out) {
    (void)clazz;
    if (out != NULL &&
        ((ufrag != NULL && (*env)->IsSameObject(env, ufrag, out)) ||
         (pwd != NULL && (*env)->IsSameObject(env, pwd, out)))) {
        return -1;
    }
    ensure_thread_entered();
    jbyte *u_raw = NULL, *p_raw = NULL, *out_raw = NULL;
    size_t u_len = 0, p_len = 0, out_len = 0;
    const uint8_t *up = acquire_in(env, ufrag, &u_raw, &u_len, NULL);
    const uint8_t *pp = acquire_in(env, pwd, &p_raw, &p_len, NULL);
    uint8_t *op = acquire_out(env, out, &out_raw, &out_len);
    int32_t rc = g_lib.bp_conn_on_network_change(
        (uint64_t)engine, (uint64_t)conn,
        up, u_len, pp, p_len, (uint64_t)tie, (uint64_t)now_ns, op, out_len);
    release_out(env, out, out_raw, rc > 0);
    release_in(env, pwd, p_raw);
    release_in(env, ufrag, u_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connSetRelayReady(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jboolean ready, jlong now_ns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_set_relay_ready(
        (uint64_t)engine, (uint64_t)conn, ready == JNI_TRUE ? 1u : 0u, (uint64_t)now_ns);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnUdpV4(
    JNIEnv *env, jclass clazz,
    jlong engine, jlong conn,
    jint local_ip_be, jint local_port, jint remote_ip_be, jint remote_port,
    jbyteArray data, jint data_len, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *data_raw = NULL;
    size_t cap = 0;
    const uint8_t *dp = acquire_in(env, data, &data_raw, &cap, NULL);
    size_t len = (data_len > 0 && (size_t)data_len <= cap) ? (size_t)data_len : 0;
    int32_t rc = g_lib.bp_conn_on_udp_v4(
        (uint64_t)engine, (uint64_t)conn,
        (uint32_t)local_ip_be, (uint16_t)local_port,
        (uint32_t)remote_ip_be, (uint16_t)remote_port,
        len > 0 ? dp : NULL, len, (uint64_t)now_ns);
    release_in(env, data, data_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnUdpV6(
    JNIEnv *env, jclass clazz,
    jlong engine, jlong conn,
    jbyteArray local_ip, jint local_port, jbyteArray remote_ip, jint remote_port,
    jbyteArray data, jint data_len, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *l_raw = NULL, *r_raw = NULL, *d_raw = NULL;
    size_t l_len = 0, r_len = 0, cap = 0;
    const uint8_t *lp = acquire_in(env, local_ip, &l_raw, &l_len, NULL);
    const uint8_t *rp = acquire_in(env, remote_ip, &r_raw, &r_len, NULL);
    const uint8_t *dp = acquire_in(env, data, &d_raw, &cap, NULL);
    size_t len = (data_len > 0 && (size_t)data_len <= cap) ? (size_t)data_len : 0;
    int32_t rc = g_lib.bp_conn_on_udp_v6(
        (uint64_t)engine, (uint64_t)conn,
        lp, l_len, (uint16_t)local_port,
        rp, r_len, (uint16_t)remote_port,
        len > 0 ? dp : NULL, len, (uint64_t)now_ns);
    release_in(env, data, d_raw);
    release_in(env, remote_ip, r_raw);
    release_in(env, local_ip, l_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnRelay(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jbyteArray data, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *data_raw = NULL;
    size_t data_len = 0;
    const uint8_t *dp = acquire_in(env, data, &data_raw, &data_len, NULL);
    int32_t rc = g_lib.bp_conn_on_relay(
        (uint64_t)engine, (uint64_t)conn, dp, data_len, (uint64_t)now_ns);
    release_in(env, data, data_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOpenStream(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_open_stream((uint64_t)engine, (uint64_t)conn);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connCloseStream(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jint stream_id, jlong now_ns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_close_stream(
        (uint64_t)engine, (uint64_t)conn, (uint16_t)stream_id, (uint64_t)now_ns);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connResetStream(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jint stream_id, jint code, jlong now_ns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_reset_stream(
        (uint64_t)engine, (uint64_t)conn, (uint16_t)stream_id, (uint16_t)code, (uint64_t)now_ns);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connStreamRxConsumed(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jint stream_id, jlong bytes, jlong now_ns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_stream_rx_consumed(
        (uint64_t)engine, (uint64_t)conn, (uint16_t)stream_id, (uint64_t)bytes, (uint64_t)now_ns);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connSend(
    JNIEnv *env, jclass clazz,
    jlong engine, jlong conn, jint stream_id, jbyteArray data, jlong now_ns) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *data_raw = NULL;
    size_t data_len = 0;
    const uint8_t *dp = acquire_in(env, data, &data_raw, &data_len, NULL);
    int32_t rc = g_lib.bp_conn_send(
        (uint64_t)engine, (uint64_t)conn, (uint16_t)stream_id, dp, data_len, (uint64_t)now_ns);
    release_in(env, data, data_raw);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connPollBatch(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jbyteArray out) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *out_raw = NULL;
    size_t out_len = 0;
    uint8_t *op = acquire_out(env, out, &out_raw, &out_len);
    int32_t rc = g_lib.bp_conn_poll_batch((uint64_t)engine, (uint64_t)conn, op, out_len);
    release_out(env, out, out_raw, rc > 0);
    return (jint)rc;
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connOnTimer(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jlong now_ns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_on_timer((uint64_t)engine, (uint64_t)conn, (uint64_t)now_ns);
}

JNIEXPORT jlong JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connNextDeadlineNs(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jlong)g_lib.bp_conn_next_deadline_ns((uint64_t)engine, (uint64_t)conn);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connClose(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jlong now_ns) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_close((uint64_t)engine, (uint64_t)conn, (uint64_t)now_ns);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connAbort(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jint reason_code) {
    (void)env;
    (void)clazz;
    ensure_thread_entered();
    return (jint)g_lib.bp_conn_abort((uint64_t)engine, (uint64_t)conn, (uint8_t)reason_code);
}

JNIEXPORT jint JNICALL
Java_ai_opencode_server_p2p_BloodP2pNative_connDescribe(
    JNIEnv *env, jclass clazz, jlong engine, jlong conn, jbyteArray out) {
    (void)clazz;
    ensure_thread_entered();
    jbyte *out_raw = NULL;
    size_t out_len = 0;
    uint8_t *op = acquire_out(env, out, &out_raw, &out_len);
    int32_t rc = g_lib.bp_conn_describe((uint64_t)engine, (uint64_t)conn, op, out_len);
    release_out(env, out, out_raw, rc > 0);
    return (jint)rc;
}
