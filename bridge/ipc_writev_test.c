// Offline request framing tests. Run ipc_writev_test.sh in a private directory.
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s failed\n", __LINE__, #x); exit(1); } } while (0)

// Script only the client's writes. Positive steps transmit that many bytes
// over real sockets, negative ones inject errno, and zero simulates no progress.
static ssize_t steps[12];
static size_t nsteps, step, vectors, scalars;
static void plan(const ssize_t *values, size_t count) {
    CHECK(count <= sizeof steps / sizeof *steps);
    if (count) memcpy(steps, values, count * sizeof *steps);
    nsteps = count;
    step = vectors = scalars = 0;
}
#define PLAN(...) plan((ssize_t[]){__VA_ARGS__}, sizeof((ssize_t[]){__VA_ARGS__}) / sizeof(ssize_t))

static ssize_t limit(size_t available) {
    if (step == nsteps) return (ssize_t)available;
    ssize_t n = steps[step++];
    if (n < 0) { errno = (int)-n; return -1; }
    CHECK((size_t)n <= available);
    return n;
}

static ssize_t client_write(int fd, const void *bytes, size_t len) {
    scalars++;
    ssize_t n = limit(len);
    return n > 0 ? write(fd, bytes, (size_t)n) : n;
}

static ssize_t client_writev(int fd, const struct iovec *parts, int count) {
    vectors++;
    CHECK(count == 2 && parts[0].iov_len && parts[1].iov_len);
    ssize_t n = limit(parts[0].iov_len + parts[1].iov_len);
    if (n <= 0) return n;
    struct iovec slice[2] = { parts[0], parts[1] };
    if ((size_t)n <= slice[0].iov_len) {
        slice[0].iov_len = (size_t)n;
        return writev(fd, slice, 1);
    }
    slice[1].iov_len = (size_t)n - slice[0].iov_len;
    return writev(fd, slice, 2);
}

#define write client_write
#define writev client_writev
#include "bambuscan_unix_ipc.h"
#undef writev
#undef write

static const BsStreamOpReq request = { .stream_id = UINT64_C(0x0102030405060708) };
static const BsMsgHeader header = {
    .magic = BAMBUSCAN_PROTOCOL_MAGIC, .version = BAMBUSCAN_PROTOCOL_VERSION,
    .cmd = BS_CMD_STREAM_SYNC, .request_id = 42, .payload_size = sizeof request
};

static void pair(int fd[2]) {
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, fd) == 0);
    int one = 1;
    CHECK(setsockopt(fd[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) == 0);
}

static void eof(int fd) {
    char extra;
    CHECK(read(fd, &extra, 1) == 0);
    CHECK(close(fd) == 0);
}

static void expect_stream_request(int fd) {
    BsMsgHeader h;
    BsStreamOpReq payload;
    CHECK(bs_ipc_read_exact(fd, &h, sizeof h) == 0);
    CHECK(memcmp(&h, &header, sizeof h) == 0);
    CHECK(bs_ipc_read_exact(fd, &payload, sizeof payload) == 0);
    CHECK(memcmp(&payload, &request, sizeof request) == 0);
}

static void send_stream(void) {
    int fd[2];
    pair(fd);
    CHECK(bs_ipc_write_request(fd[0], &header, &request) == 0);
    CHECK(step == nsteps && close(fd[0]) == 0);
    expect_stream_request(fd[1]);
    eof(fd[1]);
}

static void check_sync_reply(void) {
    const uint32_t commands[] = {BS_CMD_DEVICE_SYNC, BS_CMD_STREAM_SYNC, BS_CMD_LAUNCH_BATCH};
    for (size_t i = 0; i < sizeof commands / sizeof commands[0]; ++i) {
        for (size_t len = 0; len <= sizeof header; ++len) {
            int fd[2];
            pair(fd);
            BsIpcClient client = { PTHREAD_MUTEX_INITIALIZER, fd[0], 41 };
            BsMsgHeader h = header;
            h.cmd = commands[i];
            h.status = BS_ERR_INVALID_ARGUMENT;
            h.payload_size = 0;
            CHECK(write(fd[1], &h, len) == (ssize_t)len);
            CHECK(shutdown(fd[1], SHUT_WR) == 0);
            plan(NULL, 0);
            uint32_t status;
            int rc = bs_ipc_call(&client, h.cmd, NULL, 0, &status, NULL, NULL, NULL);
            if (len == sizeof h) {
                CHECK(rc == 0 && status == h.status);
                CHECK(close(client.fd) == 0);
            } else {
                CHECK(rc == -1 && status == BS_ERR_IO && client.fd == -1);
            }
            BsMsgHeader request_header;
            CHECK(bs_ipc_read_exact(fd[1], &request_header, sizeof request_header) == 0);
            CHECK(request_header.cmd == h.cmd && request_header.request_id == 42);
            eof(fd[1]);
            CHECK(pthread_mutex_destroy(&client.lock) == 0);
        }
    }
    puts("PASS sync error propagation, every truncated header length and no replay");
}

static void check_framing(void) {
    plan(NULL, 0);
    send_stream();
    CHECK(vectors == 1 && scalars == 0);
    for (size_t cut = 1; cut < sizeof header + sizeof request; cut++) {
        PLAN((ssize_t)cut);
        send_stream();
        CHECK(vectors == 1 && scalars == (cut < sizeof header ? 2u : 1u));
    }
    PLAN(-EINTR, -EINTR, 5, -EINTR, 1, 2, (ssize_t)sizeof header - 8, -EINTR, 2);
    send_stream();
    CHECK(vectors == 3 && scalars == 7);

    BsMsgHeader h = header, observed;
    h.cmd = BS_CMD_DEVICE_SYNC;
    h.payload_size = 0;
    int fd[2];
    pair(fd);
    PLAN(-EINTR, 4);
    CHECK(bs_ipc_write_request(fd[0], &h, NULL) == 0);
    CHECK(vectors == 0 && scalars == 3 && close(fd[0]) == 0);
    CHECK(bs_ipc_read_exact(fd[1], &observed, sizeof observed) == 0 && !memcmp(&h, &observed, sizeof h));
    eof(fd[1]);
    puts("PASS framing, every header/payload split, EINTR and header-only requests");
}

static void check_failures(void) {
    int fd[2];
    pair(fd);
    PLAN(0);
    CHECK(bs_ipc_write_request(fd[0], &header, &request) == -1 && errno == EPIPE);
    PLAN((ssize_t)sizeof header + 3, 0);
    CHECK(bs_ipc_write_request(fd[0], &header, &request) == -1 && errno == EPIPE);
    PLAN(-EIO);
    CHECK(bs_ipc_write_request(fd[0], &header, &request) == -1 && errno == EIO);
    // Stop at the first write, before any payload access or allocation.
    BsMsgHeader huge = header;
    huge.payload_size = INT_MAX;
    PLAN(-EPIPE);
    CHECK(bs_ipc_write_request(fd[0], &huge, NULL) == -1 && vectors == 0 && scalars == 1);
    CHECK(close(fd[1]) == 0);
    plan(NULL, 0);
    CHECK(bs_ipc_write_request(fd[0], &header, &request) == -1);
    CHECK(close(fd[0]) == 0);
    puts("PASS zero progress, errors, large-length fallback and disconnected peer");
}

static int listener;
static const uint64_t reply = UINT64_C(0x3141592653589793);
static uint8_t batch[(128 << 10) + 17];

static void *serve(void *unused) {
    (void)unused;
    int fd = accept(listener, NULL, NULL);
    CHECK(fd >= 0);
    expect_stream_request(fd);
    // Exercise the unchanged response path, including descriptor handoff.
    int channel[2];
    CHECK(pipe(channel) == 0 && write(channel[1], "x", 1) == 1 && close(channel[1]) == 0);
    BsMsgHeader h = header;
    h.payload_size = sizeof reply;
    struct iovec part = { &h, sizeof h };
    union { struct cmsghdr align; unsigned char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr message = { .msg_iov = &part, .msg_iovlen = 1, .msg_control = control.bytes,
                              .msg_controllen = sizeof control.bytes };
    struct cmsghdr *cm = CMSG_FIRSTHDR(&message);
    CHECK(cm != NULL);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &channel[0], sizeof(int));
    CHECK(sendmsg(fd, &message, 0) == sizeof h);
    CHECK(close(channel[0]) == 0 && write(fd, &reply, sizeof reply) == sizeof reply);

    CHECK(bs_ipc_read_exact(fd, &h, sizeof h) == 0);
    CHECK(h.cmd == BS_CMD_LAUNCH_BATCH && h.request_id == 43 && h.payload_size == sizeof batch);
    uint8_t piece[701];
    for (size_t offset = 0; offset < sizeof batch;) {
        size_t length = sizeof batch - offset;
        if (length > sizeof piece) length = sizeof piece;
        CHECK(bs_ipc_read_exact(fd, piece, length) == 0 && !memcmp(piece, batch + offset, length));
        offset += length;
    }
    h.status = BS_ERR_INVALID_ARGUMENT;
    h.payload_size = 0;
    CHECK(write(fd, &h, sizeof h) == sizeof h);
    eof(fd);
    return NULL;
}

static void check_reconnect(void) {
    for (size_t i = 0; i < sizeof batch; ++i) batch[i] = (uint8_t)(i * 23);
    int fd[2];
    pair(fd);
    BsIpcClient client = { PTHREAD_MUTEX_INITIALIZER, fd[0], 41 };
    pthread_t server;
    CHECK(pthread_create(&server, NULL, serve, NULL) == 0);
    PLAN((ssize_t)sizeof header + 3, -EPIPE, -EINTR);
    uint32_t status, length;
    void *body;
    int received;
    CHECK(bs_ipc_call(&client, header.cmd, &request, sizeof request, &status, &body, &length, &received) == 0);
    CHECK(step == nsteps && vectors == 3 && scalars == 1 && client.next_req_id == 42);
    CHECK(status == BS_OK && length == sizeof reply && body && !memcmp(body, &reply, length));
    free(body);
    char byte;
    CHECK(received >= 0 && read(received, &byte, 1) == 1 && byte == 'x' && close(received) == 0);
    uint8_t partial[sizeof header + 3];
    CHECK(bs_ipc_read_exact(fd[1], partial, sizeof partial) == 0);
    CHECK(!memcmp(partial, &header, sizeof header) && !memcmp(partial + sizeof header, &request, 3));
    eof(fd[1]);
    CHECK(bs_ipc_call(&client, BS_CMD_LAUNCH_BATCH, batch, sizeof batch, &status, NULL, NULL, NULL) == 0);
    CHECK(status == BS_ERR_INVALID_ARGUMENT && client.next_req_id == 43);
    CHECK(close(client.fd) == 0 && pthread_join(server, NULL) == 0);
    CHECK(pthread_mutex_destroy(&client.lock) == 0);
    puts("PASS partial disconnect, full replay with original ID, SCM_RIGHTS and large binary payload");
}

static void check_retry_limit(void) {
    int fd[2];
    pair(fd);
    BsIpcClient client = { PTHREAD_MUTEX_INITIALIZER, fd[0], 41 };
    uint32_t status, length;
    void *body;
    int received;
    PLAN(-EPIPE, -EPIPE);
    CHECK(bs_ipc_call(&client, header.cmd, &request, sizeof request, &status, &body, &length, &received) == -1);
    CHECK(vectors == 2 && client.next_req_id == 42 && client.fd == -1);
    CHECK(status == BS_ERR_IO && body == NULL && length == 0 && received == -1);
    eof(fd[1]);
    int retry = accept(listener, NULL, NULL);
    CHECK(retry >= 0);
    eof(retry);

    // A lost reply after a complete write is never a reason to send again.
    pair(fd);
    client.fd = fd[0];
    CHECK(shutdown(fd[1], SHUT_WR) == 0);
    plan(NULL, 0);
    CHECK(bs_ipc_call(&client, header.cmd, &request, sizeof request, &status, NULL, NULL, NULL) == -1);
    CHECK(vectors == 1 && client.next_req_id == 43 && client.fd == -1 && status == BS_ERR_IO);
    CHECK(close(fd[1]) == 0 && pthread_mutex_destroy(&client.lock) == 0);
    puts("PASS one reconnect maximum and no replay on response EOF");
}

int main(void) {
    alarm(20);
    struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = "./ipc-writev.sock" };
    CHECK(setenv("BAMBUSCAN_ENGINE_SOCK", addr.sun_path, 1) == 0);
    CHECK(setenv("BAMBUSCAN_REQUIRE_PRECOMPILED", "1", 1) == 0);
    CHECK(unsetenv("BAMBUSCAN_ENGINE_BIN") == 0);
    listener = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(listener >= 0 && bind(listener, (struct sockaddr *)&addr, sizeof addr) == 0);
    CHECK(listen(listener, 2) == 0);
    check_sync_reply();
    check_framing();
    check_failures();
    check_reconnect();
    check_retry_limit();
    CHECK(close(listener) == 0 && unlink(addr.sun_path) == 0);
    return 0;
}
