#include "reference.h"
#include <IOKit/IOMessage.h>
#include <string.h>

const uint32_t reference_can_sleep = kIOMessageCanSystemSleep;
const uint32_t reference_will_sleep = kIOMessageSystemWillSleep;
const uint32_t reference_has_powered_on = kIOMessageSystemHasPoweredOn;

size_t reference_size(void) { return sizeof(reference_message); }
size_t reference_result_offset(void) { return offsetof(reference_message, result); }

void reference_request(uint32_t key, uint8_t command, uint32_t data_size,
                       const uint8_t *payload, size_t payload_count, uint8_t *out) {
    reference_message message;
    memset(&message, 0, sizeof message);
    message.key = key;
    message.command = command;
    message.key_info.data_size = data_size;
    if (payload_count > 0) memcpy(message.payload, payload, payload_count);
    memcpy(out, &message, sizeof message);
}

void reference_response(uint32_t data_size, uint32_t data_type, uint8_t result,
                        const uint8_t *payload, size_t payload_count, uint8_t *out) {
    reference_message message;
    memset(&message, 0, sizeof message);
    message.key_info.data_size = data_size;
    message.key_info.data_type = data_type;
    message.result = result;
    if (payload_count > 0) memcpy(message.payload, payload, payload_count);
    memcpy(out, &message, sizeof message);
}
