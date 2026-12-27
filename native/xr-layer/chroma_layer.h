#pragma once
#include <GLES3/gl3.h>
namespace quest {
struct Chroma {
  bool enabled = false;
  int preset = 0;
  float similarity = .3f, smoothness = .1f, despill = .5f;
  bool valid() const;
  void bind(GLuint program) const;
};
} // namespace quest
