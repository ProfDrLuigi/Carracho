#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "../ServerLinux/carracho_protocol.h"

#define CARRACHO_TRACKER_DEFAULT_PORT 6702u
#define CARRACHO_TRACKER_EXPIRATION_SECONDS 600
#define CARRACHO_TRACKER_MAX_REGISTRATIONS 4096u
#define CARRACHO_TRACKER_BACKLOG 64
#define CARRACHO_TRACKER_MAX_NAME_LENGTH 40u
#define CARRACHO_TRACKER_MAX_DESCRIPTION_LENGTH 100u
#define CARRACHO_TRACKER_MAX_DATAGRAM 256u
#define CARRACHO_TRACKER_MAX_PENDING 64u
#define CARRACHO_TRACKER_PROBE_TIMEOUT_MS 1500

static const uint8_t k_query_magic[4] = {'C','T','Q',1};
static const uint8_t k_registration_magic[4] = {'C','T','T',1};
static const uint8_t k_list_query[3] = {'Q','L','I'};
static const char k_carracho_hello[] = "TCPCARRACHO";

typedef struct server_endpoint {
    uint8_t ipv4[4];
    uint16_t port;
} server_endpoint;

typedef struct tracker_registration {
    uint8_t ipv4[4];
    uint16_t port;
    uint8_t name_len;
    uint8_t name[255];
    uint8_t description_len;
    uint8_t description[255];
    uint16_t users;
    uint32_t flags;
    time_t last_seen;
} tracker_registration;

typedef struct tracker_state {
    pthread_mutex_t mutex;
    tracker_registration registrations[CARRACHO_TRACKER_MAX_REGISTRATIONS];
    size_t count;
    unsigned expiration_seconds;
    server_endpoint approved[CARRACHO_TRACKER_MAX_REGISTRATIONS];
    size_t approved_count;
    pthread_cond_t pending_changed;
    tracker_registration pending[CARRACHO_TRACKER_MAX_PENDING];
    size_t pending_count;
    int verification_stopping;
} tracker_state;

typedef struct connection_ctx {
    int fd;
    char peer[INET_ADDRSTRLEN];
    tracker_state *state;
} connection_ctx;

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_listener = -1;

static int connect_for_verification(int fd, const tracker_registration *entry) {
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(entry->port)};
    memcpy(&address.sin_addr, entry->ipv4, sizeof(entry->ipv4));
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0) return -1;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) < 0) {
        if (errno != EINPROGRESS) return -1;
        struct pollfd event = {.fd = fd, .events = POLLOUT};
        int error;
        socklen_t length = sizeof(error);
        if (poll(&event, 1, CARRACHO_TRACKER_PROBE_TIMEOUT_MS) != 1 ||
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) != 0 || error != 0) return -1;
    }
    struct timeval timeout = {.tv_sec = 1, .tv_usec = 500000};
    if (fcntl(fd, F_SETFL, 0) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) != 0 ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) != 0) return -1;
    return 0;
}

static int verify_handshake(int fd, unsigned client_version) {
    uint8_t hello[13];
    memcpy(hello, k_carracho_hello, sizeof(k_carracho_hello));
    hello[12] = (uint8_t)client_version;
    if (cr_write_all(fd, hello, sizeof(hello)) != 0 ||
        recv(fd, hello, sizeof(hello), MSG_WAITALL) != (ssize_t)sizeof(hello) ||
        memcmp(hello, k_carracho_hello, sizeof(k_carracho_hello)) != 0 ||
        (hello[12] != 2 && !(client_version == 2 && hello[12] == 3))) return 0;

    uint8_t header[4], ciphertext[256];
    if (recv(fd, header, sizeof(header), MSG_WAITALL) != (ssize_t)sizeof(header)) return 0;
    uint32_t length = cr_read_be32(header);
    if (length == 0 || length > sizeof(ciphertext) || length % 8 != 0 ||
        recv(fd, ciphertext, length, MSG_WAITALL) != (ssize_t)length) return 0;

    static const uint8_t key[] = {'Y', 'O', 'Y', 'O'};
    cr_buffer plaintext;
    cr_buffer_init(&plaintext);
    cr_packet packet;
    int verified = 0;
    if (cr_decode_control(ciphertext, length, key, sizeof(key), &plaintext) == 0 &&
        cr_parse_packet(plaintext.data, plaintext.len, &packet, NULL) == 0 && packet.command == 1) {
        const cr_tlv *challenge = cr_packet_field(&packet, 1);
        verified = challenge && challenge->length == 12;
    }
    cr_buffer_free(&plaintext);
    return verified;
}

static int verify_carracho_server(const tracker_registration *entry) {
    /* Modern-only servers require hello v2. Older Classic servers may require v1. */
    for (unsigned version = 2; version > 0; --version) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return 0;
        int verified = connect_for_verification(fd, entry) == 0 && verify_handshake(fd, version);
        close(fd);
        if (verified) return 1;
    }
    return 0;
}

static void log_line(const char *message, const char *detail) {
    time_t now = time(NULL);
    struct tm tmv;
    char stamp[32];
    localtime_r(&now, &tmv);
    strftime(stamp, sizeof(stamp), "%Y-%m-%dT%H:%M:%S%z", &tmv);
    if (detail && *detail) fprintf(stdout, "%s %s %s\n", stamp, message, detail);
    else fprintf(stdout, "%s %s\n", stamp, message);
    fflush(stdout);
}

static void prune_locked(tracker_state *state, time_t now) {
    size_t dst = 0;
    for (size_t i = 0; i < state->count; ++i) {
        tracker_registration *r = &state->registrations[i];
        if ((unsigned long)(now - r->last_seen) <= state->expiration_seconds) {
            if (dst != i) state->registrations[dst] = *r;
            ++dst;
        }
    }
    state->count = dst;
}

static int compare_registration(const void *a, const void *b) {
    const tracker_registration *left = a;
    const tracker_registration *right = b;
    char ln[256], rn[256];
    memcpy(ln, left->name, left->name_len); ln[left->name_len] = '\0';
    memcpy(rn, right->name, right->name_len); rn[right->name_len] = '\0';
    int c = strcasecmp(ln, rn);
    if (c != 0) return c;
    c = memcmp(left->ipv4, right->ipv4, 4);
    if (c != 0) return c;
    return left->port < right->port ? -1 : left->port > right->port ? 1 : 0;
}

static int handle_query(connection_ctx *ctx) {
    uint8_t operation[3];
    if (cr_read_exact(ctx->fd, operation, sizeof(operation)) != 0 ||
        memcmp(operation, k_list_query, sizeof(operation)) != 0) return -1;

    tracker_registration *snapshot = NULL;
    size_t count = 0;
    pthread_mutex_lock(&ctx->state->mutex);
    prune_locked(ctx->state, time(NULL));
    count = ctx->state->count;
    if (count) {
        snapshot = malloc(count * sizeof(*snapshot));
        if (snapshot) memcpy(snapshot, ctx->state->registrations, count * sizeof(*snapshot));
    }
    pthread_mutex_unlock(&ctx->state->mutex);
    if (count && !snapshot) return -1;
    if (count > 1) qsort(snapshot, count, sizeof(*snapshot), compare_registration);

    uint8_t count_wire[4];
    cr_write_be32(count_wire, (uint32_t)count);
    if (cr_write_all(ctx->fd, count_wire, sizeof(count_wire)) != 0) {
        free(snapshot);
        return -1;
    }

    for (size_t i = 0; i < count; ++i) {
        const tracker_registration *r = &snapshot[i];
        /* Classic QLI records append four reserved bytes after the 32-bit flags.
           CTT registrations do not contain this tail. */
        size_t payload_length = 18u + r->name_len + r->description_len;
        if (payload_length > 255u) {
            free(snapshot);
            return -1;
        }
        uint8_t record[256];
        size_t p = 0;
        record[p++] = (uint8_t)payload_length;
        memcpy(record + p, r->ipv4, 4); p += 4;
        cr_write_be16(record + p, r->port); p += 2;
        record[p++] = r->name_len;
        memcpy(record + p, r->name, r->name_len); p += r->name_len;
        record[p++] = r->description_len;
        memcpy(record + p, r->description, r->description_len); p += r->description_len;
        cr_write_be16(record + p, r->users); p += 2;
        cr_write_be32(record + p, r->flags); p += 4;
        memset(record + p, 0, 4); p += 4;
        if (cr_write_all(ctx->fd, record, p) != 0) {
            free(snapshot);
            return -1;
        }
    }
    free(snapshot);

    char detail[128];
    snprintf(detail, sizeof(detail), "to %s: %zu server%s", ctx->peer, count, count == 1 ? "" : "s");
    log_line("Tracker list served", detail);
    return 0;
}

static int store_registration(tracker_state *state, const tracker_registration *incoming,
                              const char *peer) {
    pthread_mutex_lock(&state->mutex);
    prune_locked(state, incoming->last_seen);
    size_t index = state->count;
    for (size_t i = 0; i < state->count; ++i) {
        tracker_registration *r = &state->registrations[i];
        if (r->port == incoming->port && memcmp(r->ipv4, incoming->ipv4, 4) == 0) {
            index = i;
            break;
        }
    }
    if (index == state->count) {
        if (state->count >= CARRACHO_TRACKER_MAX_REGISTRATIONS) {
            pthread_mutex_unlock(&state->mutex);
            return -1;
        }
        ++state->count;
    }
    state->registrations[index] = *incoming;
    size_t live_count = state->count;
    pthread_mutex_unlock(&state->mutex);

    char name[256];
    memcpy(name, incoming->name, incoming->name_len);
    name[incoming->name_len] = '\0';
    char detail[640];
    snprintf(detail, sizeof(detail), "from %s: %s (%u users, %zu live)", peer, name,
             (unsigned)incoming->users, live_count);
    log_line("Tracker registration updated", detail);
    return 0;
}

static int same_endpoint(const tracker_registration *left, const tracker_registration *right) {
    return left->port == right->port && memcmp(left->ipv4, right->ipv4, 4) == 0;
}

static int queue_registration(tracker_state *state, const tracker_registration *entry) {
    size_t i;
    for (i = 0; i < state->approved_count; ++i) {
        const server_endpoint *approved = &state->approved[i];
        if (entry->port == approved->port && memcmp(entry->ipv4, approved->ipv4, 4) == 0) break;
    }
    if (i == state->approved_count) return 0;

    pthread_mutex_lock(&state->mutex);
    for (i = 0; i < state->pending_count; ++i) {
        if (same_endpoint(&state->pending[i], entry)) break;
    }
    if (i == CARRACHO_TRACKER_MAX_PENDING || state->verification_stopping) {
        pthread_mutex_unlock(&state->mutex);
        return -1;
    }
    state->pending[i] = *entry;
    if (i == state->pending_count) ++state->pending_count;
    pthread_cond_signal(&state->pending_changed);
    pthread_mutex_unlock(&state->mutex);
    return 0;
}

static void *verification_main(void *opaque) {
    tracker_state *state = opaque;
    for (;;) {
        pthread_mutex_lock(&state->mutex);
        while (state->pending_count == 0 && !state->verification_stopping)
            pthread_cond_wait(&state->pending_changed, &state->mutex);
        if (state->verification_stopping) {
            pthread_mutex_unlock(&state->mutex);
            return NULL;
        }
        tracker_registration entry = state->pending[0];
        --state->pending_count;
        memmove(state->pending, state->pending + 1, state->pending_count * sizeof(entry));
        pthread_mutex_unlock(&state->mutex);

        char peer[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, entry.ipv4, peer, sizeof(peer))) strcpy(peer, "unknown");
        if (verify_carracho_server(&entry)) {
            entry.last_seen = time(NULL);
            store_registration(state, &entry, peer);
            continue;
        }
        pthread_mutex_lock(&state->mutex);
        for (size_t i = 0; i < state->count; ++i) {
            if (same_endpoint(&state->registrations[i], &entry)) {
                state->registrations[i] = state->registrations[--state->count];
                break;
            }
        }
        pthread_mutex_unlock(&state->mutex);
        char detail[128];
        snprintf(detail, sizeof(detail), "from %s:%u: Carracho handshake failed", peer, (unsigned)entry.port);
        log_line("Tracker registration rejected", detail);
    }
}

static int handle_registration(connection_ctx *ctx) {
    tracker_registration incoming;
    memset(&incoming, 0, sizeof(incoming));
    uint8_t fixed[6];
    if (cr_read_exact(ctx->fd, fixed, sizeof(fixed)) != 0) return -1;
    if (inet_pton(AF_INET, ctx->peer, incoming.ipv4) != 1) return -1;
    incoming.port = cr_read_be16(fixed + 4);

    if (cr_read_exact(ctx->fd, &incoming.name_len, 1) != 0 ||
        incoming.name_len > CARRACHO_TRACKER_MAX_NAME_LENGTH) return -1;
    if (incoming.name_len && cr_read_exact(ctx->fd, incoming.name, incoming.name_len) != 0) return -1;
    if (cr_read_exact(ctx->fd, &incoming.description_len, 1) != 0 ||
        incoming.description_len > CARRACHO_TRACKER_MAX_DESCRIPTION_LENGTH) return -1;
    if (incoming.description_len &&
        cr_read_exact(ctx->fd, incoming.description, incoming.description_len) != 0) return -1;

    uint8_t tail[6];
    if (cr_read_exact(ctx->fd, tail, sizeof(tail)) != 0) return -1;
    incoming.users = cr_read_be16(tail);
    incoming.flags = cr_read_be32(tail + 2);
    return queue_registration(ctx->state, &incoming);
}

static int handle_udp_registration(tracker_state *state, const uint8_t *wire, size_t length,
                                   const struct sockaddr_in *peer_address) {
    if (length < 17u || length > CARRACHO_TRACKER_MAX_DATAGRAM ||
        memcmp(wire, k_registration_magic, sizeof(k_registration_magic)) != 0) return -1;

    tracker_registration incoming;
    memset(&incoming, 0, sizeof(incoming));
    size_t p = 4;

    /* Tracker X 1.1.1 overwrites the CTT address with the UDP source IPv4. */
    memcpy(incoming.ipv4, &peer_address->sin_addr, 4);
    p += 4; /* skip the four IPv4 bytes carried in CTT */
    if (p + 2 > length) return -1;
    incoming.port = cr_read_be16(wire + p);
    p += 2;

    if (p >= length) return -1;
    incoming.name_len = wire[p++];
    if (incoming.name_len > CARRACHO_TRACKER_MAX_NAME_LENGTH ||
        p + incoming.name_len > length) return -1;
    memcpy(incoming.name, wire + p, incoming.name_len);
    p += incoming.name_len;

    if (p >= length) return -1;
    incoming.description_len = wire[p++];
    if (incoming.description_len > CARRACHO_TRACKER_MAX_DESCRIPTION_LENGTH ||
        p + incoming.description_len + 6u != length) return -1;
    memcpy(incoming.description, wire + p, incoming.description_len);
    p += incoming.description_len;

    incoming.users = cr_read_be16(wire + p);
    p += 2;
    incoming.flags = cr_read_be32(wire + p);
    return queue_registration(state, &incoming);
}

static void *connection_main(void *opaque) {
    connection_ctx *ctx = opaque;
    uint8_t magic[4];
    int result = -1;
    if (cr_read_exact(ctx->fd, magic, sizeof(magic)) == 0) {
        if (memcmp(magic, k_query_magic, 4) == 0) result = handle_query(ctx);
        else if (memcmp(magic, k_registration_magic, 4) == 0) result = handle_registration(ctx);
    }
    if (result != 0) {
        char detail[128];
        snprintf(detail, sizeof(detail), "from %s", ctx->peer);
        log_line("Tracker connection rejected", detail);
    }
    shutdown(ctx->fd, SHUT_RDWR);
    close(ctx->fd);
    free(ctx);
    return NULL;
}

static void *cleanup_main(void *opaque) {
    tracker_state *state = opaque;
    while (!g_stop) {
        struct timespec wait = {.tv_sec = 1, .tv_nsec = 0};
        nanosleep(&wait, NULL);
        time_t now = time(NULL);
        pthread_mutex_lock(&state->mutex);
        size_t before = state->count;
        prune_locked(state, now);
        size_t after = state->count;
        pthread_mutex_unlock(&state->mutex);
        if (after < before) {
            char detail[96];
            snprintf(detail, sizeof(detail), "%zu registration%s", before - after,
                     before - after == 1 ? "" : "s");
            log_line("Expired", detail);
        }
    }
    return NULL;
}

static void on_signal(int signo) {
    (void)signo;
    g_stop = 1;
    int fd = (int)g_listener;
    if (fd >= 0) shutdown(fd, SHUT_RDWR);
}

static int make_listener(uint16_t port, uint16_t *actual_port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) != 0) {
        close(fd); return -1;
    }
#ifdef SO_NOSIGPIPE
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 ||
        listen(fd, CARRACHO_TRACKER_BACKLOG) != 0) {
        close(fd); return -1;
    }
    socklen_t len = sizeof(address);
    if (getsockname(fd, (struct sockaddr *)&address, &len) != 0) {
        close(fd); return -1;
    }
    *actual_port = ntohs(address.sin_port);
    return fd;
}

static int make_udp_listener(uint16_t port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) != 0) {
        close(fd); return -1;
    }
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd); return -1;
    }
    return fd;
}

static int parse_port(const char *text, uint16_t *out) {
    char *end = NULL;
    errno = 0;
    unsigned long value = strtoul(text, &end, 10);
    if (errno || !end || *end || value == 0 || value > 65535) return -1;
    *out = (uint16_t)value;
    return 0;
}

static int load_approved_endpoints(tracker_state *state) {
    const char *configured = getenv("CARRACHO_TRACKER_APPROVED_ENDPOINTS");
    if (!configured || !*configured) return 0;
    char *endpoints = strdup(configured);
    if (!endpoints) return -1;

    int result = 0;
    char *item = endpoints;
    while (item) {
        char *next = strchr(item, ',');
        if (next) *next++ = '\0';
        char *port = strchr(item, ':');
        if (!port || state->approved_count == CARRACHO_TRACKER_MAX_REGISTRATIONS) {
            result = -1;
            break;
        }
        *port++ = '\0';
        server_endpoint *endpoint = &state->approved[state->approved_count];
        if (inet_pton(AF_INET, item, endpoint->ipv4) != 1 ||
            port[strspn(port, "0123456789")] != '\0' || parse_port(port, &endpoint->port) != 0) {
            result = -1;
            break;
        }
        ++state->approved_count;
        item = next;
    }
    free(endpoints);
    return result;
}

static void usage(FILE *stream) {
    fprintf(stream, "Usage: carracho-tracker [--port PORT]\n");
    fprintf(stream, "Default: TCP/UDP 6702. CTT registrations use UDP; CTQ/QLI uses TCP.\n");
    fprintf(stream, "Registrations expire after 600 seconds without refresh.\n");
    fprintf(stream, "Set CARRACHO_TRACKER_APPROVED_ENDPOINTS to a comma-separated list of approved IPv4:port endpoints.\n");
}

int main(int argc, char **argv) {
    uint16_t port = CARRACHO_TRACKER_DEFAULT_PORT;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) {
            usage(stdout); return 0;
        }
        if (!strcmp(argv[i], "--port")) {
            if (++i >= argc || parse_port(argv[i], &port) != 0) {
                fprintf(stderr, "carracho-tracker: invalid or missing --port value\n");
                return 2;
            }
            continue;
        }
        fprintf(stderr, "carracho-tracker: unknown argument: %s\n", argv[i]);
        return 2;
    }

    /* Detached connection handlers may still be closing when main exits. */
    static tracker_state state = {
        .mutex = PTHREAD_MUTEX_INITIALIZER,
        .pending_changed = PTHREAD_COND_INITIALIZER
    };
    state.expiration_seconds = CARRACHO_TRACKER_EXPIRATION_SECONDS;
    if (load_approved_endpoints(&state) != 0) {
        fprintf(stderr, "carracho-tracker: invalid CARRACHO_TRACKER_APPROVED_ENDPOINTS, expected IPv4:port entries\n");
        return 2;
    }

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = on_signal;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    signal(SIGPIPE, SIG_IGN);

    uint16_t actual_port = 0;
    int listener = make_listener(port, &actual_port);
    if (listener < 0) {
        fprintf(stderr, "carracho-tracker: listen failed: %s\n", strerror(errno));
        return 1;
    }
    g_listener = listener;

    int udp_listener = make_udp_listener(actual_port);
    if (udp_listener < 0) {
        fprintf(stderr, "carracho-tracker: UDP bind failed: %s\n", strerror(errno));
        close(listener);
        return 1;
    }

    pthread_t cleanup_thread;
    if (pthread_create(&cleanup_thread, NULL, cleanup_main, &state) != 0) {
        fprintf(stderr, "carracho-tracker: cleanup thread failed\n");
        close(udp_listener);
        close(listener);
        return 1;
    }

    pthread_t verification_thread;
    if (pthread_create(&verification_thread, NULL, verification_main, &state) != 0) {
        fprintf(stderr, "carracho-tracker: verification thread failed\n");
        g_stop = 1;
        close(udp_listener);
        close(listener);
        pthread_join(cleanup_thread, NULL);
        return 1;
    }

    char ready[96];
    snprintf(ready, sizeof(ready), "TCP/UDP port=%u, %zu approved endpoints",
             (unsigned)actual_port, state.approved_count);
    log_line("Carracho tracker ready", ready);

    while (!g_stop) {
        struct pollfd fds[2] = {
            {.fd = listener, .events = POLLIN},
            {.fd = udp_listener, .events = POLLIN}
        };
        int ready_count = poll(fds, 2, -1);
        if (ready_count < 0) {
            if (errno == EINTR) continue;
            fprintf(stderr, "carracho-tracker: poll failed: %s\n", strerror(errno));
            break;
        }

        if (fds[1].revents & POLLIN) {
            uint8_t wire[CARRACHO_TRACKER_MAX_DATAGRAM + 1u];
            struct sockaddr_in peer_address;
            socklen_t peer_len = sizeof(peer_address);
            ssize_t n;
            do {
                n = recvfrom(udp_listener, wire, sizeof(wire), 0,
                             (struct sockaddr *)&peer_address, &peer_len);
            } while (n < 0 && errno == EINTR);
            if (n > 0 && handle_udp_registration(&state, wire, (size_t)n, &peer_address) != 0) {
                char peer[INET_ADDRSTRLEN];
                if (!inet_ntop(AF_INET, &peer_address.sin_addr, peer, sizeof(peer)))
                    strcpy(peer, "unknown");
                log_line("Tracker UDP registration rejected", peer);
            }
        }

        if (!(fds[0].revents & POLLIN)) continue;

        struct sockaddr_in peer_address;
        socklen_t peer_len = sizeof(peer_address);
        int client = accept(listener, (struct sockaddr *)&peer_address, &peer_len);
        if (client < 0) {
            if (errno == EINTR) continue;
            if (g_stop || errno == EBADF || errno == EINVAL) break;
            fprintf(stderr, "carracho-tracker: accept failed: %s\n", strerror(errno));
            break;
        }
#ifdef SO_NOSIGPIPE
        int yes = 1;
        (void)setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
        connection_ctx *ctx = calloc(1, sizeof(*ctx));
        if (!ctx) { close(client); continue; }
        ctx->fd = client;
        ctx->state = &state;
        if (!inet_ntop(AF_INET, &peer_address.sin_addr, ctx->peer, sizeof(ctx->peer)))
            strcpy(ctx->peer, "unknown");
        pthread_t thread;
        if (pthread_create(&thread, NULL, connection_main, ctx) != 0) {
            close(client); free(ctx); continue;
        }
        pthread_detach(thread);
    }

    g_stop = 1;
    g_listener = -1;
    shutdown(listener, SHUT_RDWR);
    close(listener);
    close(udp_listener);
    pthread_mutex_lock(&state.mutex);
    state.verification_stopping = 1;
    pthread_cond_signal(&state.pending_changed);
    pthread_mutex_unlock(&state.mutex);
    pthread_join(verification_thread, NULL);
    pthread_join(cleanup_thread, NULL);
    log_line("Tracker stopped", NULL);
    return 0;
}
