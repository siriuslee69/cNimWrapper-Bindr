/* Every C construct that a header reader tends to get wrong, in one library. */
#ifndef KITCHEN_H
#define KITCHEN_H
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include <xmmintrin.h>
#if defined(_WIN32)
#define KAPI __stdcall
#else
#define KAPI
#endif
#define K_VERSION 0x00010203
#define K_ALL (~0U)
#define K_NAME "kitchen \"sink\""
#define K_RATIO 1.5f
#define K_MASK ((uint32_t)(1 << 4) | K_FLAG_B)
#define K_MAX(a, b) ((a) > (b) ? (a) : (b))
enum { K_FLAG_A = 1, K_FLAG_B = 2, K_FLAG_LAST = K_FLAG_B << 1 };
typedef enum k_mode { K_MODE_OFF = -1, K_MODE_ON, K_MODE_AUTO = 7 } k_mode;
typedef struct k_oven k_oven;
typedef struct k_pan k_pan;
typedef void (KAPI *PFN_k_done)(void *user, int code);
typedef struct { unsigned hot : 1; unsigned level : 7; int after; } k_bits;
typedef union { float f; uint32_t u; } k_word;
typedef struct k_shape {
  uint8_t kind;
  union { struct { float w, h; } rect; float radius; };
  double weights[2][3];
  int (*measure)(const struct k_shape *self);
  struct k_shape *next;
} k_shape;
struct __attribute__((packed)) k_wire { uint8_t tag; uint32_t size; };
typedef struct __attribute__((aligned(16))) k_lane { float v[4]; } k_lane;
typedef struct { size_t size; int type; } k_names;
k_oven *k_oven_new(int shelves);
void k_oven_free(k_oven *oven);
int k_oven_heat(k_oven *oven, int degrees);
int k_oven_temperature(const k_oven *oven);
int k_pan_create(k_oven *oven, const char *name, k_pan **out);
void k_pan_destroy(k_oven *oven, k_pan *pan);
const char *k_pan_name(const k_pan *pan);
int k_alive(void);
int k_sum(const float *values, size_t count, float *total);
void k_scale(float *values, size_t count, float by);
int k_mix(const float *a, const float *b, float *out, int n);
int k_orders(uint32_t *count, int *items);
void k_grow_orders(int by);
__m128 k_add4(__m128 a, __m128 b);
void KAPI k_run(PFN_k_done done, void *user, int times);
int k_format(char *out, size_t n, const char *fmt, ...);
int k_vformat(char *out, size_t n, const char *fmt, va_list args);
int k_shape_area(const k_shape *shape, float *area);
uint32_t k_wire_size(const struct k_wire *w);
int k_bits_level(k_bits b);
int k_divide(int a, int b);
static inline int k_twice(int x) { return x * 2; }
#endif
