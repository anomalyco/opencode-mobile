cmake_minimum_required(VERSION 3.22.1)
project(blood_p2p_jni LANGUAGES C)

add_library(blood_p2p_jni SHARED blood_p2p_jni.c)
set_target_properties(blood_p2p_jni PROPERTIES
    C_STANDARD 11
    C_STANDARD_REQUIRED ON
    C_EXTENSIONS OFF
)
target_compile_options(blood_p2p_jni PRIVATE -Wall -Wextra -Werror)
target_link_libraries(blood_p2p_jni PRIVATE dl)
target_link_options(blood_p2p_jni PRIVATE -Wl,-z,max-page-size=16384)
