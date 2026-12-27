#include <immivio/mpv/stereo_peak.h>
#include <stdlib.h>
#include <stdio.h>
#include <assert.h>
int main(void) {
  struct quest_peak *p = malloc(quest_peak_size(48000));
  assert(p);
  quest_peak_reset(p, 48000);
  float data[4096] = {0};
  data[0] = 0.01f;
  data[1] = -0.02f;
  assert(quest_peak_process(p, data, 288, false) == 0 && p->queued == 288);
  assert(quest_peak_process(p, data, 0, true) == 288 && p->queued == 0);
  assert(data[0] == 0.01f && data[1] == -0.02f);
  quest_peak_reset(p, 48000);
  for (int i = 0; i < 1024; i++) {
    data[2 * i] = 3.f;
    data[2 * i + 1] = -1.5f;
  }
  assert(quest_peak_process(p, data, 1024, true) == 1024);
  for (int i = 0; i < 1024; i++) {
    assert(isfinite(data[2 * i]) && fabsf(data[2 * i]) <= QP_CEILING + 0.0001f);
    assert(data[2 * i] == -2 * data[2 * i + 1]);
  }
  quest_peak_reset(p, 48000);
  data[0] = NAN;
  data[1] = INFINITY;
  assert(quest_peak_process(p, data, 1, true) == 1 && data[0] == 0 && data[1] == 0);
  free(p);
  puts("Stereo limiter 6ms latency, drain, overload, gain linking, finite samples passed");
}
