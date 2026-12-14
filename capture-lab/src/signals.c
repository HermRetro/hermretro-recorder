#include "lab.h"

void timing(uint16_t tick) {
    uint8_t i, bits[16], hex[4];
    for (i = 0; i < 4; i++) {
        hex[i] = ZERO + (tick >> 12);
        for (uint8_t j = 0; j < 4; j++) {
            bits[i*4+j] = (tick & 0x8000) ? BIT_ON : BIT_OFF;
            tick <<= 1;
        }
    }
    set_bkg_tiles(8,4,4,1,hex);
    set_bkg_tiles(2,8,16,1,bits);
}

void sound(uint8_t scene, uint8_t phase) {
    if (scene != GAME && scene != SYNC) { NR51_REG = 0; return; }
    if ((phase & 63) == 5) NR51_REG = 0;
    if (phase & 63) return;
    NR51_REG = (phase & 64) ? 0x01 : 0x10;
    NR10_REG = 0;
    NR11_REG = 0x80;
    NR12_REG = 0x70;
    NR13_REG = scene == GAME ? 0 : 0x80;
    NR14_REG = 0x87;
}
