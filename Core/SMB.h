#include <stdint.h>
#include <sys/types.h>
#include "smb2/smb2.h"
#include "smb2/libsmb2.h"
#include "smb2/libsmb2-raw.h"
#include "smb2/libsmb2-share-enum.h"
int oxi_move(struct smb2_context *, const char *, const char *, int);

// Read the SMB server GUID without starting a session or sending a login.
#include <poll.h>
#include <string.h>
#include <time.h>

static inline void worker_negotiated(struct smb2_context *ctx, int status, void *reply, void *data) {
    *(int *)data = (!status && reply) ? 1 : -1;
}

static inline void worker_connected(struct smb2_context *ctx, int status, void *unused, void *ignored) {
    void *data = smb2_get_opaque(ctx);
    if (status) { *(int *)data = -1; return; }
    struct smb2_negotiate_request req = {
        .dialect_count = 5, .security_mode = 1,
        .capabilities = SMB2_GLOBAL_CAP_LARGE_MTU | SMB2_GLOBAL_CAP_ENCRYPTION,
        .dialects = {SMB2_VERSION_0202, SMB2_VERSION_0210, SMB2_VERSION_0300,
                     SMB2_VERSION_0302, SMB2_VERSION_0311}
    };
    memcpy(req.client_guid, smb2_get_client_guid(ctx), SMB2_GUID_SIZE);
    struct smb2_pdu *pdu = smb2_cmd_negotiate_async(ctx, &req, worker_negotiated, data);
    if (!pdu) { *(int *)data = -1; return; }
    smb2_queue_pdu(ctx, pdu);
}

static inline int worker_server_guid(const char *address, uint8_t *guid) {
    struct smb2_context *ctx = smb2_init_context();
    if (!ctx) return 0;
    int done = 0;
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 5000000000ULL;
    // libsmb2 owns connect_data. Keep our stack state in the caller-owned opaque slot.
    smb2_set_opaque(ctx, &done);
    if (smb2_connect_async(ctx, address, worker_connected, NULL) == 0) {
        while (!done && clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline) {
            struct pollfd fd = {smb2_get_fd(ctx), (short)smb2_which_events(ctx), 0};
            if (fd.fd < 0 || poll(&fd, 1, 200) < 0) break;
            if (fd.revents && smb2_service(ctx, fd.revents) < 0) break;
        }
    }
    int ok = done == 1;
    if (ok) memcpy(guid, smb2_get_server_guid(ctx), SMB2_GUID_SIZE);
    smb2_destroy_context(ctx);
    return ok;
}
