# The BLE HID service and the wire protocol are the ones of the standard
# firmware, compiled from its overlay: both images speak the same protocol.
set(shared "${CMAKE_CURRENT_LIST_DIR}/../../../../firmware/overlay/main/apps/ohmydive")

idf_component_register(
    SRCS "src/dial_service.cpp" "${shared}/ble_hid_service.cpp"
    INCLUDE_DIRS "include"
    PRIV_INCLUDE_DIRS "src" "${shared}"
    REQUIRES pocket_app
    PRIV_REQUIRES
        m5_bsp_stopwatch bt esp_driver_gpio esp_driver_usb_serial_jtag
        esp_timer freertos heap log nvs_flash
    REQUIRED_IDF_TARGETS esp32s3
)
target_compile_options(${COMPONENT_LIB} PRIVATE -Wall -Wextra)
