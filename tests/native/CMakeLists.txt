find_package(Python3 3.11 REQUIRED COMPONENTS Interpreter)

foreach(name IN ITEMS mpv_json_oracle seek_trace_test subtitle_snapshot_test
                      subtitle_selection_test upstream_playback_test)
  add_executable(${name} ${name}.cpp)
  target_link_libraries(${name} PRIVATE Immivio::MpvHeaders)
  if(MSVC)
    target_compile_options(${name} PRIVATE /EHsc /W4 /WX /UNDEBUG)
  else()
    target_compile_options(${name} PRIVATE -Wall -Wextra -Werror -UNDEBUG)
  endif()
endforeach()

if(MSVC)
  # The production trace parser scans numeric fields only, with no string
  # buffers.
  target_compile_definitions(seek_trace_test PRIVATE _CRT_SECURE_NO_WARNINGS)
endif()

add_test(
  NAME mpv_json_round_trip
  COMMAND
    "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/verify_mpv_json.py"
    --executable "$<TARGET_FILE:mpv_json_oracle>" --output
    "${CMAKE_CURRENT_BINARY_DIR}/json-results")
add_test(NAME seek_trace COMMAND seek_trace_test)

add_test(
  NAME subtitle_snapshot
  COMMAND
    "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/verify_subtitle_snapshot.py"
    "$<TARGET_FILE:subtitle_snapshot_test>")

add_test(NAME subtitle_selection COMMAND subtitle_selection_test)

add_test(NAME upstream_playback COMMAND upstream_playback_test)

foreach(
  policy IN
  ITEMS audio_layout_state
        audio_output_policy
        decoder_memory
        display_order
        frame_geometry
        frame_gpu_timing
        hls_loopback
        late_frames
        network_read_policy
        playback_failure
        stereo_peak
        video_output_policy
        whisper_audio)
  if(policy MATCHES "^(display_order|hls_loopback|stereo_peak)$")
    add_executable(${policy}_test ${policy}_test.c)
  else()
    add_executable(${policy}_test ${policy}_test.cpp)
  endif()
  target_link_libraries(${policy}_test PRIVATE Immivio::MpvHeaders)
  if(MSVC)
    target_compile_options(${policy}_test PRIVATE /W4 /WX /UNDEBUG)
  else()
    target_compile_options(${policy}_test PRIVATE -Wall -Wextra -Werror
                                                  -UNDEBUG)
  endif()
  add_test(NAME ${policy} COMMAND ${policy}_test)
endforeach()

if(UNIX AND NOT APPLE)
  target_link_libraries(stereo_peak_test PRIVATE m)
endif()

add_executable(xr_layer_options_test xr_layer_options_test.cpp)
target_compile_features(xr_layer_options_test PRIVATE cxx_std_17)
target_include_directories(
  xr_layer_options_test
  PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/../../native/xr-layer"
          "${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/openxr/include")
if(MSVC)
  target_compile_options(xr_layer_options_test PRIVATE /EHsc /W4 /WX /UNDEBUG)
else()
  target_compile_options(xr_layer_options_test PRIVATE -Wall -Wextra -Werror
                                                       -UNDEBUG)
endif()
add_test(NAME xr_layer_options COMMAND xr_layer_options_test)
