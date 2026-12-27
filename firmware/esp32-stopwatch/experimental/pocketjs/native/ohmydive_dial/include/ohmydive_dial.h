#pragma once

#include "pocket_app/bridge.h"

#ifdef __cplusplus
extern "C" {
#endif

void ohmydive_dial_init(void);
void ohmydive_dial_on_request(void *context, const pocket_app_request *request);

#ifdef __cplusplus
}
#endif
