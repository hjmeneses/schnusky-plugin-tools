cmake_minimum_required(VERSION 3.28)
project(dummyobs C)

# Fuentes de OBS 33 ya compiladas por la plantilla de plugins: solo para los headers y el
# obs.lib de importación. En tiempo de ejecución se usa el obs.dll del OBS instalado.
set(OBS_SRC "" CACHE PATH "carpeta de obs-studio 33 (fuentes)")
set(OBS_BUILD "${OBS_SRC}/build_x64" CACHE PATH "su build_x64")

add_executable(dummyobs main.c)
target_include_directories(dummyobs PRIVATE "${OBS_SRC}/libobs" "${OBS_BUILD}/config" "${OBS_SRC}/deps/w32-pthreads")
target_link_libraries(dummyobs PRIVATE "${OBS_BUILD}/libobs/Release/obs.lib")
target_compile_definitions(dummyobs PRIVATE _CRT_SECURE_NO_WARNINGS)
