set(CATAP_BUNDLE_DIR "${DIST_DIR}/obs-coreaudio-tap.plugin")
set(CATAP_HELPER_APP_DIR "${CATAP_BUNDLE_DIR}/Contents/Helpers/CoreAudioTapHelper.app")

configure_file(
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/PluginInfo.plist.in"
    "${CMAKE_CURRENT_BINARY_DIR}/PluginInfo.plist"
    @ONLY
)
configure_file(
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/HelperInfo.plist.in"
    "${CMAKE_CURRENT_BINARY_DIR}/HelperInfo.plist"
    @ONLY
)

add_executable(coreaudio-tap-helper
    src/catap-helper.mm
)
target_include_directories(coreaudio-tap-helper PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_compile_options(coreaudio-tap-helper PRIVATE -fobjc-arc -Wall -Wextra)
target_link_libraries(coreaudio-tap-helper PRIVATE
    "-framework Foundation"
    "-framework AppKit"
    "-framework CoreAudio"
    "-framework AudioToolbox"
)
set_target_properties(coreaudio-tap-helper PROPERTIES
    OUTPUT_NAME "CoreAudioTapHelper"
    RUNTIME_OUTPUT_DIRECTORY "${CATAP_HELPER_APP_DIR}/Contents/MacOS"
)

add_library(obs-coreaudio-tap MODULE
    src/catap-source.mm
)
add_dependencies(obs-coreaudio-tap coreaudio-tap-helper)
target_include_directories(obs-coreaudio-tap PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_link_libraries(obs-coreaudio-tap PRIVATE
    obs::libobs
    "-framework Foundation"
    "-framework AppKit"
    "-framework CoreAudio"
)
set_target_properties(obs-coreaudio-tap PROPERTIES
    PREFIX ""
    SUFFIX ""
    OUTPUT_NAME "obs-coreaudio-tap"
    LIBRARY_OUTPUT_DIRECTORY "${CATAP_BUNDLE_DIR}/Contents/MacOS"
)

add_custom_command(TARGET obs-coreaudio-tap POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "${CATAP_BUNDLE_DIR}/Contents/Resources/locale"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${CATAP_HELPER_APP_DIR}/Contents"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_BINARY_DIR}/PluginInfo.plist"
            "${CATAP_BUNDLE_DIR}/Contents/Info.plist"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_BINARY_DIR}/HelperInfo.plist"
            "${CATAP_HELPER_APP_DIR}/Contents/Info.plist"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_SOURCE_DIR}/data/locale/en-US.ini"
            "${CATAP_BUNDLE_DIR}/Contents/Resources/locale/en-US.ini"
    COMMAND codesign --force --sign "${CODESIGN_IDENTITY}" "${CATAP_HELPER_APP_DIR}"
    COMMAND codesign --force --sign "${CODESIGN_IDENTITY}" "${CATAP_BUNDLE_DIR}"
    COMMENT "Packaging and signing obs-coreaudio-tap.plugin"
)

install(DIRECTORY "${CATAP_BUNDLE_DIR}" DESTINATION ".")
