// Godot registers OpenXR wrappers at CORE, before instance creation at SERVERS.
// Plain C GDExtension interface, 64-bit Godot with single-precision reals.
#include "gdextension/gdextension_interface.h"
#include "layer_extensions.h"
#include <cstring>
#include <string>

namespace {
struct alignas(8) Name {
  uint8_t data[8];
};
struct alignas(8) Text {
  uint8_t data[8];
};
struct alignas(8) Value {
  uint8_t data[24];
};
constexpr const char *kColorScaleBias = "XR_KHR_composition_layer_color_scale_bias";
constexpr const char *kMouse = "XR_ANDROID_mouse_interaction";
constexpr const char *kMouseProfile = "/interaction_profiles/android/mouse_interaction_android";
// OpenXRExtensionWrapper.register_extension_wrapper() in Godot 4.7's extension API.
constexpr GDExtensionInt kRegisterHash = 3218959716;
// OpenXRInteractionProfileMetadata.register_interaction_profile() and register_io_path() (4.7).
constexpr GDExtensionInt kRegisterProfileHash = 254767734;
constexpr GDExtensionInt kRegisterIoPathHash = 3443511926;

enum IoType : int64_t { kBool = 0, kVector2 = 2, kPose = 3 };
struct IoPath {
  const char *sub;
  IoType type;
};
constexpr IoPath kMouseIoPaths[] = {
    {"input/aim/pose", kPose},
    {"input/select/click", kBool},
    {"input/secondary_android/click", kBool},
    {"input/tertiary_android/click", kBool},
    {"input/scroll_android/value", kVector2},
};

bool color_scale_bias = false;
bool mouse_interaction = false;
bool alpha_blend = false;
GDExtensionClassLibraryPtr library = nullptr;
GDExtensionInterfaceStringNameNewWithLatin1Chars string_name_new = nullptr;
GDExtensionInterfaceStringNewWithUtf8Chars string_new = nullptr;
GDExtensionInterfaceGetVariantFromTypeConstructor variant_from_type = nullptr;
GDExtensionInterfaceVariantNewCopy variant_copy = nullptr;
GDExtensionInterfaceVariantDestroy variant_destroy = nullptr;
GDExtensionInterfaceVariantGetPtrDestructor destructor = nullptr;
GDExtensionInterfaceDictionaryOperatorIndex dictionary_index = nullptr;
GDExtensionInterfaceClassdbConstructObject2 construct_object = nullptr;
GDExtensionInterfaceObjectSetInstance set_instance = nullptr;
GDExtensionInterfaceClassdbGetMethodBind method_bind = nullptr;
GDExtensionInterfaceObjectMethodBindPtrcall ptrcall = nullptr;
GDExtensionInterfaceClassdbRegisterExtensionClass4 register_class = nullptr;

Name class_name{};
Name parent_name{};
Name requested_name{};
Name metadata_name{};
int instance_tag = 0; // the extension instance: the class keeps no per-object state

Name name(const char *text) {
  Name result{};
  string_name_new(&result, text, true);
  return result;
}

GDExtensionObjectPtr create_instance(void *, GDExtensionBool) {
  GDExtensionObjectPtr object = construct_object(&parent_name);
  set_instance(object, &class_name, &instance_tag);
  return object;
}

void free_instance(void *, GDExtensionClassInstancePtr) {}

void *virtual_data(void *, GDExtensionConstStringNamePtr method, uint32_t) {
  // StringNames are interned: the same text shares one pointer.
  if (std::memcmp(method, &requested_name, sizeof(Name)) == 0)
    return &requested_name;
  if (std::memcmp(method, &metadata_name, sizeof(Name)) == 0)
    return &metadata_name;

  return nullptr;
}

void request(GDExtensionTypePtr result, const char *extension, bool *enabled) {
  Text text{};
  string_new(&text, extension);
  Value key{};
  variant_from_type(GDEXTENSION_VARIANT_TYPE_STRING)(&key, &text);
  destructor(GDEXTENSION_VARIANT_TYPE_STRING)(&text);
  int64_t address = static_cast<int64_t>(reinterpret_cast<uintptr_t>(enabled));
  Value pointer{};
  variant_from_type(GDEXTENSION_VARIANT_TYPE_INT)(&pointer, &address);
  GDExtensionVariantPtr slot = dictionary_index(result, &key);
  variant_destroy(slot);
  variant_copy(slot, &pointer);
  variant_destroy(&pointer);
  variant_destroy(&key);
}

struct Texts {
  Text values[5]{};
  int count = 0;
  GDExtensionConstTypePtr add(const char *text) {
    string_new(&values[count], text);
    return &values[count++];
  }
  ~Texts() {
    for (int i = 0; i < count; ++i)
      destructor(GDEXTENSION_VARIANT_TYPE_STRING)(&values[i]);
  }
};

void register_mouse(GDExtensionObjectPtr metadata) {
  constexpr auto profile = kMouseProfile;
  constexpr auto extension = kMouse;
  constexpr auto display_name = "Android mouse";
  constexpr auto single_path = "/user/mouse";
  Name owner = name("OpenXRInteractionProfileMetadata");
  Name profile_method = name("register_interaction_profile");
  Name io_method = name("register_io_path");
  GDExtensionMethodBindPtr profile_bind =
      method_bind(&owner, &profile_method, kRegisterProfileHash);
  GDExtensionMethodBindPtr io_bind = method_bind(&owner, &io_method, kRegisterIoPathHash);
  if (!metadata || !profile_bind || !io_bind)
    return;
  {
    Name top_method = name("register_top_level_path");
    GDExtensionMethodBindPtr top_bind = method_bind(&owner, &top_method, kRegisterProfileHash);
    if (!top_bind)
      return;
    Texts texts;
    GDExtensionConstTypePtr args[] = {texts.add(display_name), texts.add(single_path),
                                      texts.add(extension)};
    ptrcall(top_bind, metadata, args, nullptr);
  }
  {
    Texts texts;
    GDExtensionConstTypePtr args[] = {texts.add(display_name), texts.add(profile),
                                      texts.add(extension)};
    ptrcall(profile_bind, metadata, args, nullptr);
  }

  for (const auto &io : kMouseIoPaths) {
    const std::string path = std::string(single_path) + "/" + io.sub;
    Texts texts;
    int64_t type = io.type;
    GDExtensionConstTypePtr args[] = {texts.add(profile),     texts.add(io.sub),
                                      texts.add(single_path), texts.add(path.c_str()),
                                      texts.add(extension),   &type};
    ptrcall(io_bind, metadata, args, nullptr);
  }
}

// _get_requested_extensions(xr_version) -> Dictionary {name: pointer to the bool Godot sets}.
// All optional: Godot enables only those the runtime offers.
// _on_register_metadata(metadata): Object arguments arrive as pointers to the object pointer.
void call_virtual(GDExtensionClassInstancePtr, GDExtensionConstStringNamePtr, void *method,
                  const GDExtensionConstTypePtr *args, GDExtensionTypePtr result) {

  if (method == &metadata_name) {
    register_mouse(*static_cast<const GDExtensionObjectPtr *>(args[0]));
    return;
  }
  request(result, kColorScaleBias, &color_scale_bias);
  request(result, kMouse, &mouse_interaction);
  request(result, "XR_FB_composition_layer_alpha_blend", &alpha_blend);
}

void initialize(void *, GDExtensionInitializationLevel level) {
  if (level != GDEXTENSION_INITIALIZATION_CORE)
    return;
  class_name = name("ImmivioLayerExtensions");
  parent_name = name("OpenXRExtensionWrapper");
  requested_name = name("_get_requested_extensions");
  metadata_name = name("_on_register_metadata");
  GDExtensionClassCreationInfo4 info{};
  info.is_exposed = false;
  info.create_instance_func = create_instance;
  info.free_instance_func = free_instance;
  info.get_virtual_call_data_func = virtual_data;
  info.call_virtual_with_data_func = call_virtual;
  register_class(library, &class_name, &parent_name, &info);
  // One wrapper for the application's lifetime; OpenXR keeps its pointer.
  GDExtensionObjectPtr wrapper = construct_object(&class_name);
  Name method = name("register_extension_wrapper");
  GDExtensionMethodBindPtr bind = method_bind(&parent_name, &method, kRegisterHash);
  if (wrapper && bind)
    ptrcall(bind, wrapper, nullptr, nullptr);
}

void deinitialize(void *, GDExtensionInitializationLevel) {}

template <typename T>
bool load(GDExtensionInterfaceGetProcAddress get, T &function, const char *symbol) {
  function = reinterpret_cast<T>(get(symbol));
  return function != nullptr;
}

} // namespace

bool quest::color_enabled() { return color_scale_bias; }
bool quest::alpha_enabled() { return alpha_blend; }

extern "C" __attribute__((visibility("default"))) GDExtensionBool immivio_layer_extensions_init(
    GDExtensionInterfaceGetProcAddress get, GDExtensionClassLibraryPtr p_library,
    GDExtensionInitialization *initialization) {
  library = p_library;

  const bool loaded = load(get, string_name_new, "string_name_new_with_latin1_chars") &&
                      load(get, string_new, "string_new_with_utf8_chars") &&
                      load(get, variant_from_type, "get_variant_from_type_constructor") &&
                      load(get, variant_copy, "variant_new_copy") &&
                      load(get, variant_destroy, "variant_destroy") &&
                      load(get, destructor, "variant_get_ptr_destructor") &&
                      load(get, dictionary_index, "dictionary_operator_index") &&
                      load(get, construct_object, "classdb_construct_object2") &&
                      load(get, set_instance, "object_set_instance") &&
                      load(get, method_bind, "classdb_get_method_bind") &&
                      load(get, ptrcall, "object_method_bind_ptrcall") &&
                      load(get, register_class, "classdb_register_extension_class4");
  if (!loaded)
    return false;
  initialization->minimum_initialization_level = GDEXTENSION_INITIALIZATION_CORE;
  initialization->initialize = initialize;
  initialization->deinitialize = deinitialize;
  initialization->userdata = nullptr;
  return true;
}
