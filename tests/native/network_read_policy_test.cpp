#include <immivio/mpv/network_read_policy.h>
#include <cassert>

int main() {
  using namespace immivio;
  assert(!valid_network_cache(63) && valid_network_cache(64));
  assert(valid_network_cache(1024) && !valid_network_cache(1025));
  OpenRangeRetry range;
  BusyServerRetry busy;
  assert(!range.take(416, true) && !range.take(503, false));
  assert(std::string_view(range.option()).empty());
  assert(range.take(416, false) && !range.take(416, false));
  for (const char *address : {"https://LOCALHOST:4001/x", "http://[::ffff:127.0.0.1]/x",
                              "http://a.localhost/x", "http://127.0.0.2/x"})
    assert(!busy.take(503, false, address));
  assert(busy.take(503, false, "https://media.example/video"));
  assert(std::string_view(range.option()) == ",curl-max-request-size=0");
  assert(!busy.take(503, false, "https://media.example/video"));
}
