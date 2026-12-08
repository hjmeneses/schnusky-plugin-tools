cmake_minimum_required(VERSION 3.20)
project(obs-shadercheck C)

# libobs headers and import library from an OBS source tree (the plugin
# template's .deps has one already built)
set(OBS_SRC "" CACHE PATH "obs-studio source tree")
set(OBS_LIB "" CACHE FILEPATH "obs.lib")

add_executable(obs-shadercheck
  src/main.c
  src/gl-shaderparser.c
  ${OBS_SRC}/libobs/graphics/effect-parser.c)

target_include_directories(obs-shadercheck PRIVATE src ${OBS_SRC}/libobs ${OBS_SRC}/build_x64/config)
target_compile_definitions(obs-shadercheck PRIVATE _CRT_SECURE_NO_WARNINGS)
target_link_libraries(obs-shadercheck PRIVATE ${OBS_LIB} d3dcompiler)
