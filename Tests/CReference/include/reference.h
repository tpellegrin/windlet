// C declarations the Swift code has to agree with. Compiled only for tests.
#include <stddef.h>
#include <stdint.h>

// An independent statement of the AppleSMC message layout, laid out by the C compiler.
typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } reference_version;
typedef struct { uint16_t version, length; uint32_t cpu, gpu, memory; } reference_limits;
typedef struct { uint32_t data_size, data_type; uint8_t attributes; } reference_key_info;

typedef struct {
    uint32_t key;
    reference_version version;
    reference_limits limits;
    reference_key_info key_info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t payload[32];
} reference_message;

size_t reference_size(void);
size_t reference_result_offset(void);
void reference_request(uint32_t key, uint8_t command, uint32_t data_size,
                       const uint8_t *payload, size_t payload_count, uint8_t *out);
void reference_response(uint32_t data_size, uint32_t data_type, uint8_t result,
                        const uint8_t *payload, size_t payload_count, uint8_t *out);

// Values of macros in IOKit/IOMessage.h, which Swift cannot import.
extern const uint32_t reference_can_sleep, reference_will_sleep, reference_has_powered_on;
