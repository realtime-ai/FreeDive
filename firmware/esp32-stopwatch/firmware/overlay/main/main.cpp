#include "apps/ohmydive/dial_app.h"
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <hal/hal.h>

extern "C" void app_main(void)
{
    ESP_LOGI("OhMyDive", "Initializing M5Stack StopWatch hardware");
    GetHAL().init();
    ESP_LOGI("OhMyDive", "Hardware ready, internal heap %u",
             static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_INTERNAL)));
    ohmydive::start();
    while (true) {
        ohmydive::tick();
        GetHAL().feedTheDog();
    }
}
