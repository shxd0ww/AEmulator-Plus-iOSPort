/* Engine unit tests: CPU/Thumb execution, the MMU, the binder protocol, virtio-net and the UART log. */
#include "aemu_internal.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static int failures = 0;
static int checks = 0;

#define CHECK(condition, message) do { \
    checks++; \
    if (!(condition)) { failures++; printf("FAIL: %s (%s:%d)\n", message, __FILE__, __LINE__); } \
} while (0)

static void put32(AemuMachine *m, uint32_t address, uint32_t value) {
    aemu_bus_write(m, address, 4, value, NULL);
}

static uint32_t get32(AemuMachine *m, uint32_t address) {
    return aemu_bus_read(m, address, 4, NULL);
}

static void test_arm_loop(void) {
    AemuMachine *m = aemu_machine_create(4u << 20);
    CHECK(m != NULL, "machine created");
    uint32_t program[] = {
        0xE3A01000, /* mov r1, #0 */
        0xE3A02001, /* mov r2, #1 */
        0xE0811002, /* add r1, r1, r2 */
        0xE2822001, /* add r2, r2, #1 */
        0xE352000B, /* cmp r2, #11 */
        0x1AFFFFFB, /* bne loop */
        0xE3A03000, /* mov r3, #0 */
        0xE59F3010, /* ldr r3, [pc, #16] */
        0xE5831000, /* str r1, [r3] */
        0xEAFFFFFE, /* b . */
        0x00000000,
        0x40001000,
    };
    aemu_machine_load(m, program, sizeof(program), 0x40008000);
    aemu_machine_set_pc(m, 0x40008000);
    aemu_machine_step(m, 100);
    CHECK(!aemu_machine_faulted(m), "arm program did not fault");
    CHECK(aemu_machine_get_reg(m, 1) == 55, "arm loop summed 1..10");
    CHECK(get32(m, 0x40001000) == 55, "arm store wrote the sum");
    aemu_machine_destroy(m);
}

static void test_thumb(void) {
    AemuMachine *m = aemu_machine_create(4u << 20);
    uint16_t program[] = { 0x2005, 0x3003, 0xE7FE }; /* movs r0,#5; adds r0,#3; b . */
    aemu_machine_load(m, program, sizeof(program), 0x40008000);
    aemu_machine_set_pc(m, 0x40008000);
    m->cpu.cpsr |= 0x20;
    aemu_machine_step(m, 20);
    CHECK(!aemu_machine_faulted(m), "thumb program did not fault");
    CHECK(aemu_machine_get_reg(m, 0) == 8, "thumb adds");
    aemu_machine_destroy(m);
}

static void test_mmu(void) {
    AemuMachine *m = aemu_machine_create(4u << 20);
    /* L1 table at 0x40004000: section 0 -> 0x40000000, full access */
    put32(m, 0x40004000, 0x40000402);
    put32(m, 0x40004000 + 0x400 * 4, 0x40000402);
    m->cpu.ttbr0 = 0x40004000;
    m->cpu.sctlr = 1;
    put32(m, 0x40001000, 0xDEADBEEF);
    uint32_t program[] = {
        0xE3A01000, /* mov r1, #0x1000 (rotated immediate: 0x1000 = 1 ror 20) */
        0xE5910000, /* ldr r0, [r1] */
        0xEAFFFFFE,
    };
    program[0] = 0xE3A01A01; /* mov r1, #0x1000 */
    aemu_machine_load(m, program, sizeof(program), 0x40008000);
    aemu_machine_set_pc(m, 0x40008000);
    aemu_machine_step(m, 10);
    CHECK(!aemu_machine_faulted(m), "mmu program did not fault");
    CHECK(aemu_machine_get_reg(m, 0) == 0xDEADBEEF, "mmu translated 0x1000 -> 0x40001000");
    aemu_machine_destroy(m);
}

static int echo_handler(void *user, uint32_t code, const void *data, size_t length,
                        void *reply, size_t capacity, size_t *reply_size, uint32_t *reply_code) {
    (void)user;
    if (length > capacity) return -1;
    memcpy(reply, data, length);
    *reply_size = length;
    *reply_code = code + 1;
    return 0;
}

static void test_binder(void) {
    void *state = aemu_binder_create();
    uint32_t handle = 0;
    CHECK(aemu_binder_add_service(state, "echo", echo_handler, NULL, &handle) == 0, "binder service added");
    const char *message = "hello binder";
    char reply[64];
    size_t reply_size = 0;
    uint32_t reply_code = 0;
    int status = aemu_binder_call(state, handle, 7, message, strlen(message) + 1,
                                  reply, sizeof(reply), &reply_size, &reply_code);
    CHECK(status == 0, "binder transaction delivered");
    CHECK(reply_size == strlen(message) + 1, "binder reply length");
    CHECK(strcmp(reply, message) == 0, "binder reply payload");
    CHECK(reply_code == 8, "binder reply code");
    status = aemu_binder_call(state, 999, 1, message, 1, reply, sizeof(reply), &reply_size, &reply_code);
    CHECK(status != 0, "dead handle rejected");
    aemu_binder_destroy(state);
}

static void test_uart_log(void) {
    AemuMachine *m = aemu_machine_create(4u << 20);
    aemu_bus_write(m, AEMU_UART_BASE, 1, 'O', NULL);
    aemu_bus_write(m, AEMU_UART_BASE, 1, 'K', NULL);
    CHECK(m->log_len == 2 && strcmp(m->log, "OK") == 0, "uart output captured in the log");
    aemu_machine_destroy(m);
}

static void setup_virtio(AemuMachine *m) {
    /* TX queue 1 */
    m->desc[1] = 0x40010000;
    m->avail[1] = 0x40012000;
    m->used[1] = 0x40013000;
    m->queue_ready[1] = 1;
    /* RX queue 0 */
    m->desc[0] = 0x40014000;
    m->avail[0] = 0x40016000;
    m->used[0] = 0x40017000;
    m->queue_ready[0] = 1;
    put32(m, 0x40010000, 0x40011000); /* desc addr low */
    put32(m, 0x40010004, 0);
    put32(m, 0x40010008, 42);
    put32(m, 0x4001000C, 0);
    put32(m, 0x40012000, 0);
    aemu_bus_write(m, 0x40012002, 2, 1, NULL);
    aemu_bus_write(m, 0x40012004, 2, 0, NULL);
    put32(m, 0x40014000, 0x40015000);
    put32(m, 0x40014004, 0);
    put32(m, 0x40014008, 2048);
    put32(m, 0x4001400C, 0);
    put32(m, 0x40016000, 0);
    aemu_bus_write(m, 0x40016002, 2, 1, NULL);
    aemu_bus_write(m, 0x40016004, 2, 0, NULL);
}

static void test_virtio_arp(void) {
    AemuMachine *m = aemu_machine_create(4u << 20);
    setup_virtio(m);
    uint8_t arp[42];
    memset(arp, 0, sizeof(arp));
    memset(arp, 0xFF, 6);
    arp[6] = 0x52; arp[7] = 0x54; arp[8] = 0x00; arp[9] = 0x12; arp[10] = 0x34; arp[11] = 0x56;
    arp[12] = 0x08; arp[13] = 0x06;
    arp[14] = 0; arp[15] = 1; arp[16] = 0x08; arp[17] = 0;
    arp[18] = 6; arp[19] = 4; arp[20] = 0; arp[21] = 1;
    memcpy(arp + 22, arp + 6, 6);
    arp[28] = 10; arp[29] = 0; arp[30] = 2; arp[31] = 15;
    arp[38] = 10; arp[39] = 0; arp[40] = 2; arp[41] = 2;
    for (int i = 0; i < 42; i++) aemu_bus_write(m, 0x40011000 + i, 1, arp[i], NULL);
    aemu_net_notify(m, 1);
    uint8_t reply[64];
    for (int i = 0; i < 42; i++) reply[i] = (uint8_t)aemu_bus_read(m, 0x40015000 + i, 1, NULL);
    CHECK(reply[12] == 0x08 && reply[13] == 0x06, "arp reply ethertype");
    CHECK(reply[20] == 0 && reply[21] == 2, "arp opcode is reply");
    CHECK(reply[28] == 10 && reply[31] == 2, "arp reply sender is the gateway");
    aemu_machine_destroy(m);
}

static void test_virtio_dhcp(void) {
    AemuMachine *m = aemu_machine_create(4u << 20);
    setup_virtio(m);
    uint8_t packet[342];
    memset(packet, 0, sizeof(packet));
    memset(packet, 0xFF, 6);
    memcpy(packet + 6, "\x52\x54\x00\x12\x34\x56", 6);
    packet[12] = 0x08; packet[13] = 0x00;
    packet[14] = 0x45; packet[16] = 0x01; packet[17] = 0x48; packet[23] = 17;
    packet[26] = 0; packet[27] = 0; packet[28] = 0; packet[29] = 0;
    packet[30] = 0xFF; packet[31] = 0xFF; packet[32] = 0xFF; packet[33] = 0xFF;
    packet[34] = 0; packet[35] = 68; packet[36] = 0; packet[37] = 67;
    packet[38] = 0x01; packet[39] = 0x48;
    packet[42] = 1; packet[43] = 2; packet[44] = 3; packet[45] = 4; /* xid */
    memcpy(packet + 70, "\x52\x54\x00\x12\x34\x56", 6); /* chaddr at 14+20+8+28 */
    put32(m, 0x40010008, (uint32_t)sizeof(packet));
    for (size_t i = 0; i < sizeof(packet); i++) aemu_bus_write(m, 0x40011000 + (uint32_t)i, 1, packet[i], NULL);
    aemu_net_notify(m, 1);
    uint8_t reply[600];
    for (int i = 0; i < 300; i++) reply[i] = (uint8_t)aemu_bus_read(m, 0x40015000 + i, 1, NULL);
    CHECK(reply[12] == 0x08 && reply[13] == 0x00, "dhcp reply is IPv4");
    CHECK(reply[23] == 17, "dhcp reply is UDP");
    CHECK(reply[34] == 0 && reply[35] == 67, "dhcp reply from server port");
    CHECK(reply[42 + 0] == 2, "dhcp reply op");
    CHECK(reply[42 + 16] == 10 && reply[42 + 19] == 15, "dhcp offered 10.0.2.15");
    aemu_machine_destroy(m);
}

int main(void) {
    test_arm_loop();
    test_thumb();
    test_mmu();
    test_binder();
    test_uart_log();
    test_virtio_arp();
    test_virtio_dhcp();
    printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
