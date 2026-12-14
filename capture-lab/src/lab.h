#ifndef LAB_H
#define LAB_H

#include <gb/gb.h>
#include <gb/cgb.h>
#include <stdint.h>

enum Scene { COLOR, PRECISION, SCROLL, OBJECTS, TEXT, GAME, STRESS, SYNC, SCENES };
enum Tile {
    PAPER, GRAY, SHADE, INK, LINES, CHECK, SLANT, ISLAND, CLOUD, RIDGE,
    GRASS, ROCK, SEA, FOAM, STARS, SPECK, ZERO, LETTER = ZERO + 16,
    BIT_OFF = LETTER + 20, BIT_ON, HERO, STEP, GEM, BUG, DOT, WAVE, FLASH, MARKER
};

#define STRIPE (MARKER + SCENES)
void load_art(void);
void draw_row(uint8_t *map, uint8_t scene, uint8_t y);
void animate(uint8_t scene, uint8_t phase);
void sound(uint8_t scene, uint8_t phase);
void timing(uint16_t tick);
#endif
