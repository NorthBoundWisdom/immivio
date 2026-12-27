#include "chroma_layer.h"
namespace quest {
bool Chroma::valid() const {
  return (preset == 0 || preset == 1) && similarity >= .01f && similarity <= .95f &&
         smoothness >= .002f && smoothness <= .5f && despill >= 0 && despill <= 1;
}
void Chroma::bind(GLuint program) const {
  glUniform1i(glGetUniformLocation(program, "chroma_preset"), enabled ? preset : -1);
  if (!enabled)
    return;
  glUniform1f(glGetUniformLocation(program, "chroma_similarity"), similarity);
  glUniform1f(glGetUniformLocation(program, "chroma_smoothness"), smoothness);
  glUniform1f(glGetUniformLocation(program, "chroma_despill"), despill);
}
} // namespace quest
