set(VTPRO_BUNDLE_DIR "${DIST_DIR}/obs-vt-pro.plugin")

configure_file(
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/PluginInfo.plist.in"
    "${CMAKE_CURRENT_BINARY_DIR}/PluginInfo.plist"
    @ONLY
)

add_library(obs-vt-pro MODULE
    src/vt-pro-encoder.mm
)
target_link_libraries(obs-vt-pro PRIVATE
    obs::libobs
    "-framework Foundation"
    "-framework VideoToolbox"
    "-framework CoreMedia"
    "-framework CoreVideo"
    "-framework CoreFoundation"
)
set_target_properties(obs-vt-pro PROPERTIES
    PREFIX ""
    SUFFIX ""
    OUTPUT_NAME "obs-vt-pro"
    LIBRARY_OUTPUT_DIRECTORY "${VTPRO_BUNDLE_DIR}/Contents/MacOS"
)

add_custom_command(TARGET obs-vt-pro POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "${VTPRO_BUNDLE_DIR}/Contents/Resources/locale"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_BINARY_DIR}/PluginInfo.plist"
            "${VTPRO_BUNDLE_DIR}/Contents/Info.plist"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_SOURCE_DIR}/data/locale/en-US.ini"
            "${VTPRO_BUNDLE_DIR}/Contents/Resources/locale/en-US.ini"
    COMMAND codesign --force --sign "${CODESIGN_IDENTITY}" "${VTPRO_BUNDLE_DIR}"
    COMMENT "Packaging and signing obs-vt-pro.plugin"
)

install(DIRECTORY "${VTPRO_BUNDLE_DIR}" DESTINATION ".")
