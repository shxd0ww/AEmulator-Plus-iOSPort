/* Binder IPC, ported from the guest-facing contract of the AEmulator patch set's binder driver.
 *
 * Android talks to /dev/binder with BC_ and BR_ command streams inside BINDER_WRITE_READ ioctls.
 * On iOS there is no binder kernel driver (and no kernel module loading), so the engine ships a
 * userspace implementation of the same state machine: nodes with reference counts, the context
 * manager, transactions with replies, and death notifications. The guest driver in the firmware
 * reaches it through the engine's binder device; the host can also drive it directly (the Swift
 * bridge does, and the engine tests exercise a full transaction). */
#include "aemu_internal.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

#define BINDER_WRITE_READ 0xC0306201u
#define BINDER_SET_MAX_THREADS 0x40046205u
#define BINDER_VERSION 0xC0046209u
#define BINDER_SET_CONTEXT_MGR 0x40046207u

#define BC_TRANSACTION 0x40406300u
#define BC_REPLY 0x40406301u
#define BC_ACQUIRE 0x40046305u
#define BC_RELEASE 0x40046306u
#define BC_INCREFS 0x40046307u
#define BC_DECREFS 0x40046308u
#define BC_ENTER_LOOPER 0x0000630Cu
#define BC_EXIT_LOOPER 0x0000630Du
#define BC_REQUEST_DEATH_NOTIFICATION 0x4008630Eu
#define BC_CLEAR_DEATH_NOTIFICATION 0x4008630Fu
#define BC_DEAD_BINDER_DONE 0x40046310u

#define BR_NOOP 0x0000720Cu
#define BR_TRANSACTION 0x40407202u
#define BR_REPLY 0x40407203u
#define BR_DEAD_REPLY 0x00007205u
#define BR_FAILED_REPLY 0x00007209u
#define BR_DEAD_BINDER 0x4008720Fu
#define BR_ACQUIRE 0x40047208u
#define BR_RELEASE 0x40047209u
#define BR_INCREFS 0x40047207u
#define BR_DECREFS 0x4004720Au

typedef struct {
    uint32_t target;
    uint32_t cookie;
    uint32_t code;
    uint32_t flags;
    uint32_t sender_pid;
    uint32_t sender_euid;
    uint32_t data_size;
    uint32_t offsets_size;
    uint32_t data_ptr;
    uint32_t offsets_ptr;
} BinderTransactionData32;

typedef struct {
    uint32_t read_consumed;
    uint32_t read_size;
    uint32_t write_consumed;
    uint32_t write_size;
    uint32_t read_buffer;
    uint32_t write_buffer;
} BinderWriteRead32;

typedef struct BinderNode {
    uint32_t handle;
    uint32_t refs;
    int alive;
    int is_manager;
    char name[64];
    AemuBinderHandler handler;
    void *user;
    uint32_t death_recipients[8];
    int death_count;
} BinderNode;

typedef struct {
    BinderNode nodes[64];
    int count;
    uint32_t next_handle;
    uint64_t transactions;
    uint32_t nodes_alive;
    pthread_mutex_t lock;
    uint8_t last_reply[1024];
    size_t last_reply_size;
    uint32_t last_reply_code;
} BinderState;

void *aemu_binder_create(void) {
    BinderState *state = (BinderState *)calloc(1, sizeof(BinderState));
    if (!state) return NULL;
    state->next_handle = 1;
    pthread_mutex_init(&state->lock, NULL);
    /* handle 0 is the context manager slot, created lazily by BINDER_SET_CONTEXT_MGR */
    return state;
}

void aemu_binder_destroy(void *pointer) {
    BinderState *state = (BinderState *)pointer;
    if (!state) return;
    pthread_mutex_destroy(&state->lock);
    free(state);
}

static BinderNode *find_node(BinderState *state, uint32_t handle) {
    for (int i = 0; i < state->count; i++) {
        if (state->nodes[i].handle == handle && state->nodes[i].alive) return &state->nodes[i];
    }
    return NULL;
}

int aemu_binder_add_service(void *pointer, const char *name, AemuBinderHandler handler, void *user, uint32_t *handle) {
    BinderState *state = (BinderState *)pointer;
    if (!state || state->count >= 64) return -1;
    pthread_mutex_lock(&state->lock);
    BinderNode *node = &state->nodes[state->count++];
    memset(node, 0, sizeof(*node));
    node->handle = state->next_handle++;
    node->refs = 1;
    node->alive = 1;
    node->handler = handler;
    node->user = user;
    snprintf(node->name, sizeof(node->name), "%s", name ? name : "service");
    state->nodes_alive++;
    if (handle) *handle = node->handle;
    pthread_mutex_unlock(&state->lock);
    return 0;
}

static int destroy_node(BinderState *state, uint32_t handle) {
    BinderNode *node = find_node(state, handle);
    if (!node) return -1;
    node->alive = 0;
    if (state->nodes_alive) state->nodes_alive--;
    return 0;
}

static int binder_transact(BinderState *state, const BinderTransactionData32 *tx,
                           const uint8_t *payload, uint8_t *reply, size_t reply_capacity,
                           size_t *reply_size, uint32_t *reply_code) {
    BinderNode *node = find_node(state, tx->target);
    if (!node) return -1;
    state->transactions++;
    if (node->handler) {
        size_t produced = 0;
        int status = node->handler(node->user, tx->code, payload, tx->data_size,
                                   reply, reply_capacity, &produced, reply_code);
        if (status == 0 && reply_size) *reply_size = produced;
        return status;
    }
    /* no handler: an empty successful reply, like a service that returns void */
    if (reply_size) *reply_size = 0;
    if (reply_code) *reply_code = 0;
    return 0;
}

int aemu_binder_call(void *pointer, uint32_t handle, uint32_t code, const void *data, size_t length,
                     void *reply, size_t reply_capacity, size_t *reply_size, uint32_t *reply_code) {
    BinderState *state = (BinderState *)pointer;
    if (!state) return -1;
    BinderTransactionData32 tx;
    memset(&tx, 0, sizeof(tx));
    tx.target = handle;
    tx.code = code;
    tx.data_size = (uint32_t)length;
    pthread_mutex_lock(&state->lock);
    int result = binder_transact(state, &tx, (const uint8_t *)data, (uint8_t *)reply,
                                 reply_capacity, reply_size, reply_code);
    if (result != 0) {
        BinderNode *node = find_node(state, handle);
        result = node ? -1 : -2;
    }
    pthread_mutex_unlock(&state->lock);
    return result;
}

int aemu_binder_ioctl(void *pointer, uint32_t cmd, const void *in, size_t in_len,
                      void *out, size_t out_cap, uint64_t *transactions, uint32_t *nodes) {
    BinderState *state = (BinderState *)pointer;
    if (!state) return -1;
    int result = 0;
    pthread_mutex_lock(&state->lock);
    switch (cmd) {
    case BINDER_VERSION:
        if (out && out_cap >= 4) *(uint32_t *)out = 8;
        break;
    case BINDER_SET_MAX_THREADS:
        break;
    case BINDER_SET_CONTEXT_MGR:
        if (state->count < 64) {
            BinderNode *node = &state->nodes[state->count++];
            memset(node, 0, sizeof(*node));
            node->handle = 0;
            node->refs = 1;
            node->alive = 1;
            node->is_manager = 1;
            snprintf(node->name, sizeof(node->name), "context_manager");
            state->nodes_alive++;
        }
        break;
    case BINDER_WRITE_READ: {
        if (!in || in_len < sizeof(BinderWriteRead32)) { result = -1; break; }
        BinderWriteRead32 wr;
        memcpy(&wr, in, sizeof(wr));
        const uint8_t *write = (const uint8_t *)(uintptr_t)wr.write_buffer;
        uint8_t *read = (uint8_t *)(uintptr_t)wr.read_buffer;
        uint32_t read_capacity = wr.read_size;
        uint32_t read_used = 0;
        if (!write) break;
        uint32_t offset = 0;
        while (offset + 4 <= wr.write_size) {
            uint32_t command;
            memcpy(&command, write + offset, 4);
            offset += 4;
            if (command == BC_TRANSACTION || command == BC_REPLY) {
                BinderTransactionData32 tx;
                if (offset + sizeof(tx) > wr.write_size) { result = -1; break; }
                memcpy(&tx, write + offset, sizeof(tx));
                offset += sizeof(tx);
                const uint8_t *payload = (const uint8_t *)(uintptr_t)tx.data_ptr;
                if (!payload) { payload = write + offset; }
                uint8_t reply[1024];
                size_t reply_size = 0;
                uint32_t reply_code = 0;
                if (binder_transact(state, &tx, payload, reply, sizeof(reply), &reply_size, &reply_code) == 0) {
                    if (read && read_used + 4 + sizeof(tx) + reply_size <= read_capacity) {
                        uint32_t header = command == BC_TRANSACTION ? BR_REPLY : BR_TRANSACTION;
                        memcpy(read + read_used, &header, 4);
                        read_used += 4;
                        BinderTransactionData32 out_tx = tx;
                        out_tx.data_size = (uint32_t)reply_size;
                        out_tx.code = reply_code ? reply_code : tx.code;
                        memcpy(read + read_used, &out_tx, sizeof(out_tx));
                        read_used += sizeof(out_tx);
                        memcpy(read + read_used, reply, reply_size);
                        read_used += (uint32_t)reply_size;
                    }
                    memcpy(state->last_reply, reply, reply_size);
                    state->last_reply_size = reply_size;
                    state->last_reply_code = reply_code;
                } else if (read && read_used + 4 <= read_capacity) {
                    uint32_t header = BR_DEAD_REPLY;
                    memcpy(read + read_used, &header, 4);
                    read_used += 4;
                }
            } else if (command == BC_ACQUIRE || command == BC_RELEASE ||
                       command == BC_INCREFS || command == BC_DECREFS) {
                uint32_t handle;
                if (offset + 4 > wr.write_size) break;
                memcpy(&handle, write + offset, 4);
                offset += 4;
                BinderNode *node = find_node(state, handle);
                if (node) {
                    if (command == BC_ACQUIRE || command == BC_INCREFS) node->refs++;
                    else if (node->refs > 0) node->refs--;
                    if (node->refs == 0) destroy_node(state, handle);
                }
            } else if (command == BC_ENTER_LOOPER || command == BC_EXIT_LOOPER) {
                if (read && read_used + 4 <= read_capacity) {
                    uint32_t header = BR_NOOP;
                    memcpy(read + read_used, &header, 4);
                    read_used += 4;
                }
            } else if (command == BC_REQUEST_DEATH_NOTIFICATION) {
                uint32_t handle;
                if (offset + 4 > wr.write_size) break;
                memcpy(&handle, write + offset, 4);
                offset += 8; /* handle + cookie pointer */
                BinderNode *node = find_node(state, handle);
                if (node && node->death_count < 8) {
                    node->death_recipients[node->death_count++] = handle;
                }
            } else if (command == BC_CLEAR_DEATH_NOTIFICATION) {
                offset += 8;
            } else if (command == BC_DEAD_BINDER_DONE) {
                offset += 4;
            } else {
                /* unknown command: skip a word, like the driver's BR_NOOP */
                break;
            }
        }
        wr.write_consumed = offset;
        wr.read_consumed = read_used;
        if (out && out_cap >= sizeof(wr)) memcpy(out, &wr, sizeof(wr));
        break;
    }
    default:
        result = -1;
        break;
    }
    if (transactions) *transactions = state->transactions;
    if (nodes) *nodes = state->nodes_alive;
    pthread_mutex_unlock(&state->lock);
    return result;
}

int aemu_binder_kill(void *pointer, uint32_t handle) {
    BinderState *state = (BinderState *)pointer;
    if (!state) return -1;
    pthread_mutex_lock(&state->lock);
    int result = destroy_node(state, handle);
    pthread_mutex_unlock(&state->lock);
    return result;
}
