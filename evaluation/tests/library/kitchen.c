#include "kitchen.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static atomic_int alive, orders = 3;
struct k_oven { int shelves, degrees; atomic_int pans; };
struct k_pan { char name[32]; k_oven *home; };
k_oven *k_oven_new(int shelves) {
  if (shelves < 1) return NULL;
  k_oven *o = calloc(1, sizeof *o);
  o->shelves = shelves; alive++;
  return o;
}
void k_oven_free(k_oven *o) { if (!o || o->pans) abort(); alive--; free(o); }
int k_oven_heat(k_oven *o, int d) { if (d > 300) return -1; o->degrees += d; return 0; }
int k_oven_temperature(const k_oven *o) { return o->degrees; }
int k_pan_create(k_oven *o, const char *name, k_pan **out) {
  if (strlen(name) > 31) return 7;
  k_pan *p = calloc(1, sizeof *p);
  strcpy(p->name, name); p->home = o; o->pans++; alive++; *out = p;
  return 0;
}
void k_pan_destroy(k_oven *o, k_pan *p) { if (!p || p->home != o) abort(); o->pans--; alive--; free(p); }
const char *k_pan_name(const k_pan *p) { return p->name; }
int k_alive(void) { return alive; }
int k_sum(const float *v, size_t n, float *t) { *t = 0; for (size_t i = 0; i < n; i++) *t += v[i]; return 0; }
void k_scale(float *v, size_t n, float by) {
  __m128 k = _mm_set1_ps(by); size_t i = 0;
  for (; i + 4 <= n; i += 4) _mm_store_ps(v + i, _mm_mul_ps(_mm_load_ps(v + i), k));
  for (; i < n; i++) v[i] *= by;
}
int k_mix(const float *a, const float *b, float *o, int n) { for (int i = 0; i < n; i++) o[i] = a[i] + b[i]; return 0; }
int k_orders(uint32_t *c, int *items) {
  int have = orders;
  if (!items) { *c = have; return 0; }
  int n = *c < (uint32_t)have ? (int)*c : have;
  for (int i = 0; i < n; i++) items[i] = i * 10;
  *c = n;
  return n < have ? 5 : 0;
}
void k_grow_orders(int by) { orders += by; }
__m128 k_add4(__m128 a, __m128 b) { return _mm_add_ps(a, b); }
void KAPI k_run(PFN_k_done done, void *user, int times) { for (int i = 0; i < times; i++) done(user, i); }
int k_format(char *o, size_t n, const char *f, ...) { va_list a; va_start(a, f); int r = vsnprintf(o, n, f, a); va_end(a); return r; }
int k_vformat(char *o, size_t n, const char *f, va_list a) { return vsnprintf(o, n, f, a); }
int k_shape_area(const k_shape *s, float *a) { *a = s->rect.w * s->rect.h; return 0; }
uint32_t k_wire_size(const struct k_wire *w) { return w->size; }
int k_bits_level(k_bits b) { return b.level; }
int k_divide(int a, int b) { return b ? a / b : 0; }
