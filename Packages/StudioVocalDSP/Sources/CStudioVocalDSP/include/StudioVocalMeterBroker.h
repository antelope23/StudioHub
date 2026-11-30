#pragma once

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioVocalMeterBroker StudioVocalMeterBroker;

// Start and stop off the audio thread. The path is the signed App Group container.
StudioVocalMeterBroker* studio_vocal_meter_broker_start(const char* container_path);
void studio_vocal_meter_broker_stop(StudioVocalMeterBroker* broker);
bool studio_vocal_meter_broker_snapshot(const StudioVocalMeterBroker* broker, float* input_peak, float* output_peak);

#ifdef __cplusplus
}
#endif
