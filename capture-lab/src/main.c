#include "lab.h"

static uint8_t *maps[] = {(uint8_t *)0x9800, (uint8_t *)0x9c00};

static void clear_actors(void) {
    for (uint8_t i = 0; i < 17; i++) hide_sprite(i);
}

static void prepare(uint8_t scene) {
    uint8_t y;
    for (y = 0; y < 18; y++) draw_row(maps[scene & 1],scene,y);
}

// The default GBDK VBlank handler copies shadow OAM. Prepare the next sprites
// and the hidden map during the preceding frame, then switch maps in VBlank.
void main(void) {
    uint8_t scene = COLOR, phase = 0, keys = 0, held, pressed, counter = 0;
    uint16_t tick = 0;
    DISPLAY_OFF;
    cpu_fast();
    load_art();
    NR52_REG = 0x80;
    NR50_REG = 0x55;
    SPRITES_8x8;
    SHOW_BKG;
    SHOW_SPRITES;
    for (;;) {
        DISPLAY_OFF;
        LCDC_REG &= ~LCDCF_BG9C00;
        move_bkg(0,0);
        clear_actors();
        NR51_REG = 0;
        phase = 0;
        tick = 0;
        if (counter) {
            fill_bkg_rect(0,0,20,18,PAPER);
            VBK_REG = 1;
            fill_bkg_rect(0,0,20,18,0);
            VBK_REG = 0;
        } else prepare(scene);
        DISPLAY_ON;
        for (;;) {
            held = joypad();
            pressed = held & ~keys;
            keys = held;
            if (pressed & J_SELECT) { counter ^= 1; break; }
            if (pressed & J_START) { counter = 0; scene = COLOR; break; }
            if (counter) {
                vsync();
                timing(tick++);
                continue;
            }
            if (pressed & (J_LEFT | J_RIGHT)) {
                scene = (scene + ((pressed & J_RIGHT) ? 1 : 7)) & 7;
                break;
            }
            if (!phase) {
                clear_actors();
                set_sprite_prop(1,0);
            }
            if (phase < 144 && (phase & 7) == 0)
                draw_row(maps[1-(scene&1)], (scene+1)&7, phase>>3);
            animate(scene,phase);
            vsync();
            if (scene & 1) LCDC_REG |= LCDCF_BG9C00;
            else LCDC_REG &= ~LCDCF_BG9C00;
            SCX_REG = scene == SCROLL || scene == GAME ? phase : (scene == STRESS ? phase*3 : 0);
            sound(scene,phase);
            if (scene == TEXT) {
                set_bkg_tile_xy(9,15,ZERO+(phase>>4));
                set_bkg_tile_xy(10,15,ZERO+(phase&15));
            }
            if (++phase == 0) scene = (scene+1)&7;
        }
    }
}
