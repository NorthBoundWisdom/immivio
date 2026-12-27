// Immivio stereo downmix protection. The resampler owns the history and
// compensates the queued duration. No code here runs on an AO callback.
#pragma once
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

// Six ~1 ms blocks of lookahead. Inspect the reconstructed peaks in the
// output block and the next four, allowing one more for the right FIR wing.
// Eight blocks also retain the left wing at wraparound.
enum { QP_TAPS = 32, QP_BLOCKS = 8, QP_DELAY = 6 };
#define QP_CEILING 0.86f

struct quest_peak {
  int block, pos, queued;
  float gain, step, next;
  float limits[QP_BLOCKS];
  float kernel[3][QP_TAPS];
  float bound;
  float pcm[][2];
};

static inline int quest_peak_block(int rate) {
  int frames = rate / 1000 + (rate % 1000 != 0);
  return frames < QP_TAPS / 2 ? QP_TAPS / 2 : frames;
}

static inline size_t quest_peak_size(int rate) {
  return sizeof(struct quest_peak) + sizeof(float[2]) * QP_BLOCKS * quest_peak_block(rate);
}

static inline void quest_peak_reset(struct quest_peak *p, int rate) {
  memset(p, 0, quest_peak_size(rate));
  p->block = quest_peak_block(rate);
  p->gain = p->next = 1;
  for (int i = 0; i < QP_BLOCKS; i++)
    p->limits[i] = 1;

  // Three fractional phases plus the original samples. Each Blackman
  // windowed sinc has unity DC gain. Track the L1 bound for a quiet fast path.
  const double pi = 3.141592653589793;
  for (int phase = 0; phase < 3; phase++) {
    double sum = 0, norm = 0;
    for (int j = 0; j < QP_TAPS; j++) {
      double x = pi * (j - (QP_TAPS / 2 - 1) - (phase + 1) * 0.25);
      double w = x / (QP_TAPS / 2);
      double k = sin(x) / x * (0.42 + 0.5 * cos(w) + 0.08 * cos(2 * w));
      p->kernel[phase][j] = k;
      sum += k;
    }
    for (int j = 0; j < QP_TAPS; j++) {
      p->kernel[phase][j] /= sum;
      norm += fabs(p->kernel[phase][j]);
    }
    p->bound = fmaxf(p->bound, norm);
  }
}

static inline float quest_peak_limit(struct quest_peak *p, int block) {
  const int n = p->block, length = QP_BLOCKS * n;
  int start = (block * n + length - (QP_TAPS / 2 - 1)) % length;
  float max = 0, local = 0;
  for (int i = 0; i < n + QP_TAPS - 1; i++) {
    const float *v = p->pcm[(start + i) % length];
    float a = fmaxf(fabsf(v[0]), fabsf(v[1]));
    local = fmaxf(local, a);
    if (i >= QP_TAPS / 2 - 1 && i < n + QP_TAPS / 2 - 1)
      max = fmaxf(max, a);
  }
  if (local * p->bound <= QP_CEILING)
    return 1;
  for (int i = 0; i < n; i++) {
    float left[3] = {0}, right[3] = {0};
    int index = (start + i) % length;
    for (int j = 0; j < QP_TAPS; j++) {
      const float *v = p->pcm[index];
      for (int k = 0; k < 3; k++) {
        left[k] += v[0] * p->kernel[k][j];
        right[k] += v[1] * p->kernel[k][j];
      }
      if (++index == length)
        index = 0;
    }
    for (int k = 0; k < 3; k++)
      max = fmaxf(max, fmaxf(fabsf(left[k]), fabsf(right[k])));
  }
  return max > QP_CEILING ? QP_CEILING / max : 1;
}

static inline void quest_peak_envelope(struct quest_peak *p, int writing) {
  int newest = (writing + QP_BLOCKS - 2) % QP_BLOCKS;
  p->limits[newest] = quest_peak_limit(p, newest);
  int playing = (writing + QP_BLOCKS - QP_DELAY) % QP_BLOCKS;
  float now = p->limits[playing];
  // All channels share one gain. Approach the most restrictive upcoming
  // peak by its deadline and recover at most unity gain over ~120 ms.
  p->gain = fminf(p->next, now);
  p->next = fminf(now, p->gain + 1.0f / 120);
  for (int i = 1; i <= QP_DELAY - 2; i++) {
    float limit = p->limits[(playing + i) % QP_BLOCKS];
    p->next = fminf(p->next, p->gain + (limit - p->gain) / i);
  }
  p->step = (p->next - p->gain) / p->block;
}

// Interleaved stereo in place. On drain the caller reserves queued extra
// frames. Padding for the detector is never emitted, even on very short clips.
static inline int quest_peak_process(struct quest_peak *p, float *data, int count, bool drain) {
  const int length = QP_BLOCKS * p->block, delay = QP_DELAY * p->block;
  const int total = count + (drain ? delay : 0);
  int out = 0;
  for (int i = 0; i < total && (i < count || p->queued); i++) {
    if (p->pos % p->block == 0)
      quest_peak_envelope(p, p->pos / p->block);
    for (int c = 0; c < 2; c++) {
      float x = i < count ? data[2 * i + c] : 0;
      p->pcm[p->pos][c] = isfinite(x) ? x : 0;
    }
    if (p->queued < delay) {
      p->queued++;
    } else {
      const float *v = p->pcm[(p->pos + length - delay) % length];
      data[2 * out] = v[0] * p->gain;
      data[2 * out + 1] = v[1] * p->gain;
      out++;
    }
    p->gain += p->step;
    if (++p->pos == length)
      p->pos = 0;
  }
  if (drain)
    p->queued = 0;
  return out;
}
