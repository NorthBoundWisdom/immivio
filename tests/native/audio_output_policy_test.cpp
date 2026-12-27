#include <immivio/mpv/audio_output_policy.h>
#include <cassert>
#include <map>
#include <string>

int main() {
  std::map<std::string, std::string> options;
  auto set = [&](auto key, auto value) { options[key] = value; };
  immivio::audio::stereo_output(set);
  assert(options.size() == 2 && options["audio-channels"] == "stereo");
  assert(options["immivio-stereo-peak"] == "yes");
  options.clear();
  immivio::audio::stereo_output(set, false);
  assert(options.size() == 1 && options["audio-channels"] == "stereo");
  assert(immivio::audio::ducked_volume(130, 1) == 130);
  assert(immivio::audio::ducked_volume(80, 0) == 0);
  assert(std::abs(immivio::audio::ducked_volume(80, 0.125) - 40) < 1e-8);
}
