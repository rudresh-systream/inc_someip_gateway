// *******************************************************************************
// Systream Tech India Pvt. Ltd.
// vsomeip_sender.cpp — Event publisher demo for inc_someip_gateway
//
// Architecture: VM Linux (x86_64)  →  Ethernet  →  Jetson Nano (aarch64)
//
// This app uses the vsomeip C++ API directly — the same API that the repo's
// `someipd` daemon uses internally (see src/someipd/routing.cpp). The gateway
// stack (gatewayd + someipd) bridges score::socom (SHM IPC) to vsomeip, but
// for a standalone cross-machine demo we talk vsomeip directly.
//
// SOME/IP identifiers match the repo's integration-test vsomeip.json:
//   service  0x1234 / instance 0x5678 / event 0x8778 / eventgroup 0x8778
// *******************************************************************************

#include <vsomeip/vsomeip.hpp>   // vsomeip main header — application, runtime, payload types

#include <atomic>                // std::atomic<bool> for graceful shutdown flag
#include <chrono>                // std::chrono::seconds for sleep
#include <csignal>               // signal(), SIGINT, SIGTERM
#include <cstdint>               // fixed-width integer types
#include <iomanip>               // std::hex, std::setw for log formatting
#include <iostream>              // std::cout, std::cerr for console output
#include <memory>                // std::shared_ptr used by vsomeip API
#include <set>                   // std::set<eventgroup_t> for offer_event
#include <string>                // std::string for payload message building
#include <thread>                // std::thread to run vsomeip event loop off main

// ---------------------------------------------------------------------------
// SOME/IP identifiers — must match vsomeip_sender.json.tmpl and receiver side
// ---------------------------------------------------------------------------
// service_t    = uint16_t — identifies the SOME/IP service (like a "server type")
// instance_t   = uint16_t — identifies which physical instance of that service
// event_t      = uint16_t — identifies which event within the service
// eventgroup_t = uint16_t — groups related events; clients subscribe per group
static const vsomeip::service_t    SERVICE_ID    = 0x1234U;
static const vsomeip::instance_t   INSTANCE_ID   = 0x5678U;
static const vsomeip::event_t      EVENT_ID      = 0x8778U;
static const vsomeip::eventgroup_t EVENTGROUP_ID = 0x8778U;

// ---------------------------------------------------------------------------
// Application state
// ---------------------------------------------------------------------------
static std::shared_ptr<vsomeip::application> g_app;     // vsomeip application handle
static std::atomic<bool>                     g_running{true}; // main loop flag

// ---------------------------------------------------------------------------
// on_state — called by vsomeip when this app registers with the routing daemon
// ---------------------------------------------------------------------------
// vsomeip::state_type_e::ST_REGISTERED  → routing daemon accepted us; safe to offer
// vsomeip::state_type_e::ST_DEREGISTERED → routing daemon lost us; stop offering
static void on_state(vsomeip::state_type_e state) {
    if (state == vsomeip::state_type_e::ST_REGISTERED) {
        std::cout << "[SENDER] Registered with vsomeip routing — offering service..." << std::endl;

        // Declare which eventgroup(s) this event belongs to.
        // std::set<eventgroup_t> because one event can belong to multiple groups.
        std::set<vsomeip::eventgroup_t> groups;
        groups.insert(EVENTGROUP_ID);

        // offer_event: tells vsomeip that this application PROVIDES the event.
        //   ET_EVENT     = standard pub/sub event (not a field; no cached last value)
        //   ET_SELECTIVE = unicast-targeted event (not used here)
        //   ET_FIELD     = event with initial-value semantics (matches Event_mode::update_and_initial_value in socom)
        // Using ET_EVENT because the repo's integration vsomeip.json sets "is_field": "false"
        g_app->offer_event(
            SERVICE_ID, INSTANCE_ID, EVENT_ID,
            groups,
            vsomeip::event_type_e::ET_EVENT   // plain event, no field caching
        );

        // offer_service: broadcasts via SOME/IP Service Discovery (SD) multicast
        // 224.244.224.245:30490/UDP so receivers can find us.
        // After this, the SD daemon starts sending periodic OfferService entries.
        g_app->offer_service(SERVICE_ID, INSTANCE_ID);

        std::cout << "[SENDER] Service 0x" << std::hex << SERVICE_ID
                  << "/0x" << INSTANCE_ID << " offered." << std::endl;
    } else {
        std::cout << "[SENDER] De-registered from vsomeip routing." << std::endl;
    }
}

// ---------------------------------------------------------------------------
// Signal handler — sets the shutdown flag so the main loop exits cleanly
// ---------------------------------------------------------------------------
static void signal_handler(int /*sig*/) {
    g_running.store(false);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
int main() {
    std::signal(SIGINT,  signal_handler);   // Ctrl-C
    std::signal(SIGTERM, signal_handler);   // docker stop / kill

    // vsomeip::runtime::get() returns the singleton runtime object.
    // The runtime reads VSOMEIP_CONFIGURATION env var (set by entrypoint_sender.sh)
    // to find the vsomeip JSON config with our unicast IP and SD settings.
    auto runtime = vsomeip::runtime::get();

    // create_application: creates a named app; name must match "applications[].name"
    // in vsomeip_sender.json.tmpl so the routing daemon can identify this client.
    g_app = runtime->create_application("vsomeip_sender");

    // init(): parses config, connects to local vsomeip routing daemon (someipd-routing).
    // Returns false if config is missing or malformed.
    if (!g_app->init()) {
        std::cerr << "[SENDER] vsomeip init() failed — check VSOMEIP_CONFIGURATION path"
                  << std::endl;
        return 1;
    }

    // register_state_handler: callback fired when registration with routing changes.
    // Using this (instead of calling offer_service directly) is the correct vsomeip
    // pattern — ensures the routing manager is ready before we announce services.
    g_app->register_state_handler(on_state);

    // start() is blocking — runs the vsomeip I/O loop (boost::asio under the hood).
    // We launch it in a separate thread so the main thread can drive the publish loop.
    std::thread vsomeip_thread([&]() {
        std::cout << "[SENDER] vsomeip event loop started." << std::endl;
        g_app->start();   // blocks until g_app->stop() is called
    });

    // Publish one event per second until stopped
    uint32_t counter = 0U;
    while (g_running.load()) {
        // create_payload: allocates a new vsomeip::payload object (heap-allocated buffer)
        auto payload = runtime->create_payload();

        // Build a human-readable message string
        // In a real ECU application this would be serialised with SOME/IP serialisation
        // (e.g. LoLa serialiser in the socom stack), but for the demo plain text is fine.
        std::string msg = "Systream SOME/IP Demo Event #" + std::to_string(++counter)
                        + " | service=0x1234 event=0x8778";

        // vsomeip payload stores raw bytes; copy string bytes into a vector<byte_t>
        std::vector<vsomeip::byte_t> data(
            reinterpret_cast<const vsomeip::byte_t*>(msg.data()),
            reinterpret_cast<const vsomeip::byte_t*>(msg.data() + msg.size())
        );
        payload->set_data(data);   // hand buffer to payload

        // notify(): pushes the event to ALL currently subscribed clients over the wire.
        // vsomeip serialises this as a SOME/IP notification message (message type 0x02)
        // and sends it UDP-unicast to each subscriber's IP:port negotiated during SD.
        g_app->notify(SERVICE_ID, INSTANCE_ID, EVENT_ID, payload);

        std::cout << "[SENDER] Published: " << msg << std::endl;

        std::this_thread::sleep_for(std::chrono::seconds(1));  // 1 Hz publish rate
    }

    std::cout << "[SENDER] Shutting down..." << std::endl;

    // Graceful teardown: withdraw SD offer so receivers get a StopOffer entry
    g_app->stop_offer_service(SERVICE_ID, INSTANCE_ID);

    // stop(): signals the boost::asio loop in vsomeip_thread to exit
    g_app->stop();
    vsomeip_thread.join();

    std::cout << "[SENDER] Done." << std::endl;
    return 0;
}
