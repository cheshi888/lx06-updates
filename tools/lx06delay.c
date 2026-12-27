/* LX06 LADSPA stereo delay for Bluetooth dual-output alignment.
   Control port 0: delay in milliseconds (0..500). Audio in L/R, out L/R.
   Ring buffer, zero-filled at start; delay changes take effect on
   next PCM open (plugin instance recreated), no clicks mid-stream. */
#include <stdlib.h>
#include <string.h>

typedef float LADSPA_Data;
typedef struct _LADSPA_Descriptor LADSPA_Descriptor;
typedef void *LADSPA_Handle;
typedef int LADSPA_PortDescriptor;
typedef struct {
  LADSPA_PortDescriptor HintDescriptor;
  LADSPA_Data LowerBound, UpperBound;
} LADSPA_PortRangeHint;
struct _LADSPA_Descriptor {
  unsigned long UniqueID;
  const char *Label;
  int Properties;
  const char *Name;
  const char *Maker;
  const char *Copyright;
  unsigned long PortCount;
  const LADSPA_PortDescriptor *PortDescriptors;
  const char * const *PortNames;
  const LADSPA_PortRangeHint *PortRangeHints;
  void *ImplementationData;
  LADSPA_Handle (*instantiate)(const LADSPA_Descriptor *, unsigned long);
  void (*connect_port)(LADSPA_Handle, unsigned long, LADSPA_Data *);
  void (*activate)(LADSPA_Handle);
  void (*run)(LADSPA_Handle, unsigned long);
  void (*run_adding)(LADSPA_Handle, unsigned long);
  void (*set_run_adding_gain)(LADSPA_Handle, LADSPA_Data);
  void (*deactivate)(LADSPA_Handle);
  void (*cleanup)(LADSPA_Handle);
};
#define P_INPUT 0x1
#define P_OUTPUT 0x2
#define P_CONTROL 0x4
#define P_AUDIO 0x8
#define H_BOUNDED_BELOW 0x1
#define H_BOUNDED_ABOVE 0x2

#define MAX_MS 500
typedef struct {
  LADSPA_Data *delay_ms, *in_l, *in_r, *out_l, *out_r;
  unsigned long rate, cap, pos, delay;
  float *buf_l, *buf_r;
} Delay;

static LADSPA_Handle instantiate(const LADSPA_Descriptor *d, unsigned long rate) {
  (void)d;
  Delay *s = calloc(1, sizeof(Delay));
  if (!s) return NULL;
  s->rate = rate ? rate : 48000;
  s->cap = s->rate * MAX_MS / 1000 + 1;
  s->buf_l = calloc(s->cap, sizeof(float));
  s->buf_r = calloc(s->cap, sizeof(float));
  if (!s->buf_l || !s->buf_r) { free(s->buf_l); free(s->buf_r); free(s); return NULL; }
  return s;
}
static void connect_port(LADSPA_Handle h, unsigned long port, LADSPA_Data *loc) {
  Delay *s = h;
  switch (port) {
    case 0: s->delay_ms = loc; break;
    case 1: s->in_l = loc; break;
    case 2: s->in_r = loc; break;
    case 3: s->out_l = loc; break;
    case 4: s->out_r = loc; break;
  }
}
static void activate(LADSPA_Handle h) {
  Delay *s = h;
  memset(s->buf_l, 0, s->cap * sizeof(float));
  memset(s->buf_r, 0, s->cap * sizeof(float));
  s->pos = 0;
  float ms = s->delay_ms ? *s->delay_ms : 0;
  if (!(ms >= 0)) ms = 0;  /* also catches NaN */
  if (ms > MAX_MS) ms = MAX_MS;
  s->delay = (unsigned long)(ms * (float)s->rate / 1000.0f + 0.5f);
}
static void run(LADSPA_Handle h, unsigned long count) {
  Delay *s = h;
  if (!s->in_l || !s->out_l) return;
  for (unsigned long i = 0; i < count; i++) {
    /* write first, then read delay frames back: delay=0 must pass
       through, not replay the sample from cap-1 frames ago (the old
       read-before-write order did exactly that; callers omitted the
       plugin at delay=0 to dodge it) */
    s->buf_l[s->pos] = s->in_l[i];
    s->buf_r[s->pos] = s->in_r ? s->in_r[i] : s->in_l[i];
    unsigned long r = (s->pos + s->cap - s->delay) % s->cap;
    float ol = s->buf_l[r], orr = s->buf_r[r];
    s->out_l[i] = ol;
    if (s->out_r) s->out_r[i] = orr;
    s->pos = (s->pos + 1) % s->cap;
  }
}
static void cleanup(LADSPA_Handle h) {
  Delay *s = h;
  free(s->buf_l); free(s->buf_r); free(s);
}
static const LADSPA_PortDescriptor ports[] = {
  P_INPUT | P_CONTROL, P_INPUT | P_AUDIO, P_INPUT | P_AUDIO,
  P_OUTPUT | P_AUDIO, P_OUTPUT | P_AUDIO
};
static const char * const names[] = {"Delay (ms)", "In L", "In R", "Out L", "Out R"};
static const LADSPA_PortRangeHint hints[] = {
  {H_BOUNDED_BELOW | H_BOUNDED_ABOVE, 0, MAX_MS},
  {0, 0, 0}, {0, 0, 0}, {0, 0, 0}, {0, 0, 0}
};
static const LADSPA_Descriptor desc = {
  0x6c7836, "lx06_delay", 0, "LX06 Stereo Delay", "LX06", "None",
  5, ports, names, hints, NULL,
  instantiate, connect_port, activate, run, NULL, NULL, NULL, cleanup
};
const LADSPA_Descriptor *ladspa_descriptor(unsigned long index) {
  return index == 0 ? &desc : NULL;
}
