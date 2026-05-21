cmake_minimum_required(VERSION 3.16)
project(vsomeip_demo LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# ============================================================
# Find vsomeip3
# ============================================================
# CMAKE_PREFIX_PATH is passed from Docker:
#   x86 native build:   -DCMAKE_PREFIX_PATH=/opt/vsomeip-install
#   aarch64 cross build: -DCMAKE_PREFIX_PATH=/opt/vsomeip-arm64
# find_library searches PREFIX_PATH/lib first, then /usr/local/lib, /usr/lib
find_library(VSOMEIP3_LIB
    NAMES vsomeip3
    HINTS
        ${CMAKE_PREFIX_PATH}/lib
        /opt/vsomeip-arm64/lib
        /opt/vsomeip-install/lib
        /usr/local/lib
        /usr/lib
    REQUIRED
)
find_path(VSOMEIP3_INCLUDE
    NAMES vsomeip/vsomeip.hpp
    HINTS
        ${CMAKE_PREFIX_PATH}/include
        /opt/vsomeip-arm64/include
        /opt/vsomeip-install/include
        /usr/local/include
        /usr/include
    REQUIRED
)
message(STATUS "[vsomeip_demo] vsomeip3 lib    : ${VSOMEIP3_LIB}")
message(STATUS "[vsomeip_demo] vsomeip3 include: ${VSOMEIP3_INCLUDE}")

# ============================================================
# Find Boost
# ============================================================
# During cross-compilation from Dockerfile.receiver, Boost arm64 headers
# are at /usr/include (arch-independent) and libs at /usr/lib/aarch64-linux-gnu.
# The BOOSTROOT / BOOST_LIBRARYDIR hints below handle both native and cross cases.
if(DEFINED BOOST_LIBRARYDIR)
    # Cross-compile path: explicitly set by Dockerfile cmake invocation
    find_package(Boost REQUIRED
        COMPONENTS system thread log log_setup filesystem program_options
        HINTS ${BOOST_LIBRARYDIR}
        NO_CMAKE_SYSTEM_PATH
    )
else()
    # Native path: CMake finds Boost normally
    find_package(Boost REQUIRED
        COMPONENTS system thread log log_setup filesystem program_options
    )
endif()
message(STATUS "[vsomeip_demo] Boost libs: ${Boost_LIBRARIES}")

# ============================================================
# Helper: configure one demo target
# ============================================================
function(setup_vsomeip_target TARGET SRC)
    add_executable(${TARGET} ${SRC})
    target_include_directories(${TARGET} PRIVATE
        ${VSOMEIP3_INCLUDE}
        ${Boost_INCLUDE_DIRS}
    )
    target_link_libraries(${TARGET} PRIVATE
        ${VSOMEIP3_LIB}
        ${Boost_LIBRARIES}
        pthread
    )
    # Embed the vsomeip lib path so the binary finds libvsomeip3.so at runtime
    # even when LD_LIBRARY_PATH is not set. ${CMAKE_PREFIX_PATH}/lib covers both
    # /opt/vsomeip-install/lib (sender) and /opt/vsomeip-arm64/lib (receiver).
    set_target_properties(${TARGET} PROPERTIES
        INSTALL_RPATH "${CMAKE_PREFIX_PATH}/lib;/opt/vsomeip-install/lib;/opt/vsomeip-arm64/lib"
        BUILD_WITH_INSTALL_RPATH TRUE
    )
endfunction()

# ============================================================
# Targets
# ============================================================
setup_vsomeip_target(vsomeip_sender   sender/sender.cpp)
setup_vsomeip_target(vsomeip_receiver receiver/receiver.cpp)

message(STATUS "=== vsomeip_demo configured ===")
