#pragma once

#include <cmath>
#include <cstdint>

namespace immivio {

// A sustained audio lead even with late frames dropped indicates that the
// decoder is the bottleneck. Show decoded frames until sync stays healthy.
class LateFrames {
public:
  static constexpr double behind_seconds = 0.5, caught_up_seconds = 0.1;
  static constexpr int64_t behind_us = 2000000, caught_up_us = 5000000;

  bool shown() const { return shown_; }
  /** The clock jumped or stands still on purpose: what was seen before says nothing about now. */
  void interrupted() { since_us_ = -1; }
  /** [behind]: how far the picture trails the sound, in seconds. True when the choice changed. */
  bool observe(double behind, int64_t now_us) {
    if (!std::isfinite(behind) ||
        !(shown_ ? behind < caught_up_seconds : behind >= behind_seconds)) {
      since_us_ = -1;
      return false;
    }
    if (since_us_ < 0)
      since_us_ = now_us;
    if (now_us - since_us_ < (shown_ ? caught_up_us : behind_us))
      return false;
    shown_ = !shown_;
    since_us_ = -1;
    return true;
  }

private:
  bool shown_ = false;
  int64_t since_us_ = -1;
};

} // namespace immivio
