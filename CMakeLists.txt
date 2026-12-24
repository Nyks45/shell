cmake_minimum_required(VERSION 3.19)

if(NOT DEFINED VERSION)
    execute_process(COMMAND git describe --tags --abbrev=0
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        OUTPUT_VARIABLE VERSION
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )

    if("${VERSION}" STREQUAL "")
        message(FATAL_ERROR "VERSION is not set and failed to get from git")
    endif()
endif()

if(NOT DEFINED GIT_REVISION)
    execute_process(COMMAND git rev-parse HEAD
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        OUTPUT_VARIABLE GIT_REVISION
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )

    if("${GIT_REVISION}" STREQUAL "")
        message(FATAL_ERROR "GIT_REVISION is not set and failed to get from git")
    endif()
endif()

string(REGEX REPLACE "^v" "" VERSION "${VERSION}")

project(caelestia-shell VERSION ${VERSION} LANGUAGES C CXX)

include(GNUInstallDirs)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lib")

set(DISTRIBUTOR "Unset" CACHE STRING "Distributor")
set(ENABLE_MODULES "extras;plugin;shell" CACHE STRING "Modules to build/install")
option(ENABLE_RUST "Build Rust helper binaries (replaces Python daemons)" ON)
set(INSTALL_LIBDIR "${CMAKE_INSTALL_LIBDIR}/caelestia" CACHE STRING "Library install dir")
set(INSTALL_QMLDIR "${CMAKE_INSTALL_LIBDIR}/qt6/qml" CACHE STRING "QML install dir")
set(INSTALL_QSCONFDIR "${CMAKE_INSTALL_SYSCONFDIR}/xdg/quickshell/caelestia" CACHE STRING "Quickshell config install dir")
set(INSTALL_APPDIR "${CMAKE_INSTALL_DATADIR}/applications" CACHE STRING "Desktop entry install dir")

add_compile_definitions(
    QT_NO_CAST_FROM_ASCII
    QT_NO_CAST_TO_ASCII
    QT_NO_CAST_FROM_BYTEARRAY
)

add_compile_options(
    -Wall -Wextra -Wpedantic -Wshadow -Wconversion
    -Wold-style-cast -Wnull-dereference -Wdouble-promotion
    -Wformat=2 -Wfloat-equal -Woverloaded-virtual
    -Wsign-conversion -Wredundant-decls -Wswitch
    -Wunreachable-code
)

if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")
    add_compile_options(-Wunused-lambda-capture -Wno-nonportable-include-path)
endif()

if("extras" IN_LIST ENABLE_MODULES)
    add_subdirectory(extras)
endif()

if("plugin" IN_LIST ENABLE_MODULES)
    add_subdirectory(plugin)
endif()

if("shell" IN_LIST ENABLE_MODULES)
    find_program(QSB_EXECUTABLE NAMES qsb PATHS /usr/lib/qt6/bin REQUIRED)
    file(MAKE_DIRECTORY "${CMAKE_BINARY_DIR}/assets/shaders")
    set(SHELL_QSB "")
    foreach(shader liquid.frag wallpaper-transition.frag wallpaper-pieces.vert wallpaper-pieces.frag)
        add_custom_command(
            OUTPUT "${CMAKE_BINARY_DIR}/assets/shaders/${shader}.qsb"
            COMMAND "${QSB_EXECUTABLE}" --glsl "100 es,120,150" --hlsl 50 --msl 12 -o "${CMAKE_BINARY_DIR}/assets/shaders/${shader}.qsb" "${CMAKE_SOURCE_DIR}/assets/shaders/${shader}"
            DEPENDS "${CMAKE_SOURCE_DIR}/assets/shaders/${shader}"
            VERBATIM
        )
        list(APPEND SHELL_QSB "${CMAKE_BINARY_DIR}/assets/shaders/${shader}.qsb")
    endforeach()
    # The desktop widgets' shaders (widgets/shaders), built here with a GLSL ES variant: the .qsb files they
    # ships have none, and Qt then warns that the pipeline's stages share no GLSL ES version
    file(MAKE_DIRECTORY "${CMAKE_BINARY_DIR}/widgets/shaders")
    set(WIDGETS_QSB "")
    foreach(shader glitch liquid outline snapgrid glasslight)
        add_custom_command(
            OUTPUT "${CMAKE_BINARY_DIR}/widgets/shaders/${shader}.frag.qsb"
            COMMAND "${QSB_EXECUTABLE}" --glsl "100 es,120,150" --hlsl 50 --msl 12 -o "${CMAKE_BINARY_DIR}/widgets/shaders/${shader}.frag.qsb" "${CMAKE_SOURCE_DIR}/widgets/shaders/${shader}.frag"
            DEPENDS "${CMAKE_SOURCE_DIR}/widgets/shaders/${shader}.frag"
            COMMENT "Compiling the desktop widgets' ${shader}.frag shader"
            VERBATIM
        )
        list(APPEND WIDGETS_QSB "${CMAKE_BINARY_DIR}/widgets/shaders/${shader}.frag.qsb")
    endforeach()
    add_custom_target(shell_shaders ALL DEPENDS ${SHELL_QSB} ${WIDGETS_QSB})

    foreach(dir assets components daemons modules widgets services utils)
        install(DIRECTORY ${dir} DESTINATION "${INSTALL_QSCONFDIR}")
    endforeach()

    install(FILES ${SHELL_QSB} DESTINATION "${INSTALL_QSCONFDIR}/assets/shaders")
    install(FILES ${WIDGETS_QSB} DESTINATION "${INSTALL_QSCONFDIR}/widgets/shaders")

    install(PROGRAMS assets/wrap_term_launch.sh assets/caelestia-launch assets/caelestia-paint assets/paint-paste.sh DESTINATION "${INSTALL_QSCONFDIR}/assets")

    # The settings' root helper (named actions only) and its polkit action: the
    # shell's own password prompt, remembered for a few minutes
    install(PROGRAMS assets/caelestia-paint DESTINATION "${INSTALL_LIBDIR}")
    install(PROGRAMS assets/caelestia-admin assets/caelestia-set-password assets/caelestia-gaming assets/caelestia-shell-run assets/caelestia-shell-restart assets/caelestia-launch DESTINATION "${INSTALL_LIBDIR}")
    # The webcam presence sensor (lock/wake/dim) and the rule that lets the seat user read it
    install(PROGRAMS assets/caelestia-presence DESTINATION "${INSTALL_LIBDIR}")
install(PROGRAMS assets/caelestia-camera DESTINATION "${INSTALL_LIBDIR}")
install(PROGRAMS assets/caelestia-face-list DESTINATION "${INSTALL_LIBDIR}")
install(PROGRAMS assets/caelestia-keyring DESTINATION "${INSTALL_LIBDIR}")
install(PROGRAMS assets/caelestia-studio-effects DESTINATION "${INSTALL_LIBDIR}")
    install(FILES assets/udev/70-caelestia-presence.rules DESTINATION "${CMAKE_INSTALL_LIBDIR}/udev/rules.d")
    # Lets the VPN toggle start and stop on-demand VPN services (WARP) without a password
    install(FILES assets/polkit/50-caelestia-vpn-on-demand.rules DESTINATION "${CMAKE_INSTALL_DATADIR}/polkit-1/rules.d")
    if(ENABLE_RUST)
        find_program(CARGO_EXECUTABLE NAMES cargo HINTS "$ENV{HOME}/.cargo/bin" REQUIRED)
        set(RUST_TARGET_DIR "${CMAKE_BINARY_DIR}/rust-target")
        add_custom_target(caelestia_rust_helpers ALL
            COMMAND "${CARGO_EXECUTABLE}" build --release
                --manifest-path "${CMAKE_SOURCE_DIR}/rust/Cargo.toml"
                --target-dir "${RUST_TARGET_DIR}"
                -p caelestia-helper
            WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}/rust"
            COMMENT "Building Rust multicall helper (caelestia-helper)"
            VERBATIM
        )
        install(PROGRAMS "${RUST_TARGET_DIR}/release/caelestia-helper" DESTINATION "${INSTALL_LIBDIR}")
        if(IS_ABSOLUTE "${INSTALL_LIBDIR}")
            set(_rust_install_libdir "${INSTALL_LIBDIR}")
        else()
            set(_rust_install_libdir "\${CMAKE_INSTALL_PREFIX}/${INSTALL_LIBDIR}")
        endif()
        if(IS_ABSOLUTE "${INSTALL_QSCONFDIR}")
            set(_rust_install_qsconfdir "${INSTALL_QSCONFDIR}")
        else()
            set(_rust_install_qsconfdir "\${CMAKE_INSTALL_PREFIX}/${INSTALL_QSCONFDIR}")
        endif()
        foreach(applet caelestia-adblock caelestia-dnsd caelestia-bt-agent caelestia-netd caelestia-vpn-split caelestia-disks caelestia-spotify caelestia-devices caelestia-packages caelestia-system caelestia-session caelestia-shell-style live-wallpaper caelestia-wpe-scan caelestia-wpe-steam)
            install(CODE "
                set(_dir \"\$ENV{DESTDIR}${_rust_install_libdir}\")
                string(REGEX REPLACE \"//+\" \"/\" _dir \"\${_dir}\")
                file(MAKE_DIRECTORY \"\${_dir}\")
                file(CREATE_LINK \"caelestia-helper\" \"\${_dir}/${applet}\" SYMBOLIC)
            ")
        endforeach()
        install(CODE "
            set(_target \"${_rust_install_libdir}/caelestia-helper\")
            string(REGEX REPLACE \"//+\" \"/\" _target \"\${_target}\")
            set(_link \"\$ENV{DESTDIR}${_rust_install_qsconfdir}/assets/caelestia-session\")
            string(REGEX REPLACE \"//+\" \"/\" _link \"\${_link}\")
            get_filename_component(_link_dir \"\${_link}\" DIRECTORY)
            file(MAKE_DIRECTORY \"\${_link_dir}\")
            file(CREATE_LINK \"\${_target}\" \"\${_link}\" SYMBOLIC)
            set(_link2 \"\$ENV{DESTDIR}${_rust_install_qsconfdir}/assets/live-wallpaper\")
            string(REGEX REPLACE \"//+\" \"/\" _link2 \"\${_link2}\")
            file(CREATE_LINK \"\${_target}\" \"\${_link2}\" SYMBOLIC)
        ")
    else()
        install(PROGRAMS assets/caelestia-session assets/live-wallpaper DESTINATION "${INSTALL_QSCONFDIR}/assets")
        install(PROGRAMS assets/caelestia-adblock assets/caelestia-bt-agent assets/caelestia-vpn-split assets/caelestia-disks assets/caelestia-spotify assets/caelestia-devices assets/caelestia-packages assets/caelestia-system assets/caelestia-session assets/caelestia-shell-style DESTINATION "${INSTALL_LIBDIR}")
    endif()
    install(FILES assets/systemd-user/caelestia-devices.service assets/systemd-user/caelestia-touchpad-edges.service assets/systemd-user/caelestia-battery-use.service assets/systemd-user/caelestia-gamelogs.path assets/systemd-user/caelestia-gamelogs.service assets/systemd-user/caelestia-clipboard.service DESTINATION "${CMAKE_INSTALL_LIBDIR}/systemd/user")
    install(FILES assets/systemd/caelestia-login.service assets/systemd/caelestia-plymouth-handoff.socket assets/systemd/caelestia-plymouth-handoff.service DESTINATION "${CMAKE_INSTALL_LIBDIR}/systemd/system")
    install(FILES assets/pam.d/caelestia-login DESTINATION "${CMAKE_INSTALL_SYSCONFDIR}/pam.d")
    install(FILES assets/org.caelestia.shell.admin.policy DESTINATION "${CMAKE_INSTALL_DATADIR}/polkit-1/actions")

    # The settings app (Nexus), Paint, and Game Hub in app launchers
    install(FILES assets/caelestia-settings.desktop assets/caelestia-paint.desktop assets/caelestia-gamehub.desktop DESTINATION "${INSTALL_APPDIR}")

    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/shell.qml")
    file(READ shell.qml SHELL_QML)
    string(REPLACE "settings.watchFiles: true" "settings.watchFiles: false" SHELL_QML "${SHELL_QML}")
    file(WRITE "${CMAKE_BINARY_DIR}/qml/shell.qml" "${SHELL_QML}")
    install(FILES "${CMAKE_BINARY_DIR}/qml/shell.qml" DESTINATION "${INSTALL_QSCONFDIR}")

    install(FILES paint.qml nexus-software.qml DESTINATION "${INSTALL_QSCONFDIR}")
    install(FILES LICENSE DESTINATION "${INSTALL_QSCONFDIR}")
endif()
