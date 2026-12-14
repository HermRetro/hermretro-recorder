#include "lab.h"

static uint8_t glyph(char ch) {
    if (ch == ' ') return PAPER;
    return ZERO + (ch <= '9' ? ch - '0' : ch - 'A' + 10);
}

static uint8_t landscape(uint8_t x, uint8_t y) {
    if (y < 7) return ((x + y * 3) & 7) == 0 ? CLOUD : PAPER;
    if (y < 12) {
        uint8_t top = 7 + ((x ^ (x >> 1)) & 3);
        if (y < top) return PAPER;
        return y == top ? RIDGE : GRAY;
    }
    if (y == 12) return GRASS;
    if (y < 15) return (x & 3) == 0 ? ROCK : SHADE;
    return (x + y) & 1 ? SEA : FOAM;
}

void draw_row(uint8_t *map, uint8_t scene, uint8_t y) {
    uint8_t x, tile, attr, ids[32], attrs[32];
    static const char * const menu[] = {"CAPTURE LAB 1", "PLAY         ", "SOUND        ", "OPTIONS      "};
    for (x = 0; x < 32; x++) {
        tile = PAPER;
        attr = 0;
        switch (scene) {
        case COLOR:
            if (y && y < 17) {
                attr = (y-1) >> 1;
                tile = x < 5 ? PAPER : (x < 10 ? GRAY : (x < 15 ? SHADE : INK));
            }
            break;
        case PRECISION:
            tile = LINES + ((x >> 2) & 3);
            if (y >= 9) { attr = 3; if (tile == LINES) tile = STRIPE; }
            if (x == 0 || x == 19 || !y || y == 17) tile = INK;
            if (!x && !y) tile = ISLAND;
            break;
        case SCROLL:
        case GAME:
            attr = y < 12 ? 5 : (y < 15 ? 6 : 7);
            tile = landscape(x, y);
            break;
        case OBJECTS:
            attr = 7;
            tile = ((x ^ y) & 1) ? STARS : PAPER;
            break;
        case TEXT:
            if (x >= 4 && x < 17 && y >= 3 && y <= 12 && y % 3 == 0)
                tile = glyph(menu[y/3-1][x-4]);
            break;
        case STRESS:
            tile = ((x ^ y) & 1) ? SPECK : STARS;
            attr = 3 + ((x + y) & 3);
            break;
        case SYNC:
            tile = INK;
            break;
        }
        ids[x] = tile;
        attrs[x] = attr;
    }
    set_tiles(0,y,32,1,map,ids);
    VBK_REG = 1;
    set_tiles(0,y,32,1,map,attrs);
    VBK_REG = 0;
}

static void actor(uint8_t n, uint8_t tile, uint8_t x, uint8_t y) {
    set_sprite_tile(n,tile);
    move_sprite(n,x+8,y+16);
}

void animate(uint8_t scene, uint8_t phase) {
    uint8_t i, x, jump;
    actor(0, MARKER+scene, 0, 0);
    set_sprite_prop(0,1);
    switch (scene) {
    case OBJECTS:
    case STRESS:
        for (i = 1; i <= 16; i++) {
            x = phase * ((i & 3)+1) + i*31;
            actor(i, scene == STRESS ? DOT : (i & 1 ? BUG : GEM), x, i*8);
        }
        break;
    case TEXT:
        actor(1, GEM, 16, 48+24*((phase>>5)%3));
        break;
    case GAME:
        actor(10, ZERO + (phase >> 4), 140, 5);
        actor(11, ZERO + (phase & 15), 148, 5);
        jump = phase & 63;
        if (jump > 31) jump = 63-jump;
        actor(1, (phase & 8) ? HERO : STEP, 32, 88-((jump*(64-jump))>>5));
        actor(2, BUG, 192-phase, 88);
        for (i = 0; i < 6; i++) actor(i+3, GEM, 96+i*32-phase, 62);
        actor(9, WAVE, 120-(phase<<1), 124);
        break;
    case SYNC:
        if ((phase & 63) < 5) {
            set_sprite_prop(1,1);
            actor(1, FLASH, 76, 68);
        } else hide_sprite(1);
        break;
    }
}
