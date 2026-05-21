// *******************************************************************************
// Systream Tech India Pvt. Ltd.
// vsomeip_receiver.cpp — Event subscriber demo for inc_someip_gateway
//
// Architecture: VM Linux (x86_64)  →  Ethernet  →  Jetson Nano (aarch64)
//
// This runs on the Jetson Nano (aarch64, kernel 4.9.337-tegra).
// Uses vsomeip C++ API — the same API used by `someipd` in the gateway repo.
//
// Flow:
//  1. request_service  → start looking for 0x1234/0x5678 via SD
//  2. on_availability  → called when service found; call subscribe()
//  3. on_message       → called each time an event 0x8778 arrives
// *******************************************************************************

#include <vsomeip/vsomeip.hpp>   // vsomeip full API header

#include <atomic>                // std::atomic for signal-safe shutdown flag
#include <chrono>                // std::chrono::milliseconds for sleep
#include <csignal>               // signal(), SIGINT, SIGTERM
#include <cstdint>               // uint8_t, uint16_t (vsomeip byte types)
#include <iostream>              // std::cout, std::cerr
#include <memory>                // std::shared_ptr used throughout vsomeip API
#include <set>                   // std::set<eventgroup_t>
#include <string>                // std::string for payload decoding
#include <thread>                // std::this_thread::sleep_for in wait loop

// ---------------------------------------------------------------------------
// SOME/IP identifiers — must match sender side and vsomeip_receiver.json.tmpl
// ---------------------------------------------------------------------------
static const vsomeip::service_t    SERVICE_ID    = 0x1234U;
static const vsomeip::instance_t   INSTANCE_ID   = 0x5678U;
static const vsomeip::event_t      EVENT_ID      = 0x8778U;
static const vsomeip::eventgroup_t EVENTGROUP_ID = 0x8778U;

// ---------------------------------------------------------------------------
// Application globals
// ---------------------------------------------------------------------------
static std::shared_ptr<vsomeip::application> g_app;
static std::atomic<bool>                     g_running{true};

// ---------------------------------------------------------------------------
// on_availability — fired by vsomeip when a matching service appears or leaves
// ---------------------------------------------------------------------------
// service  = the service_t that changed (should always be SERVICE_ID here)
// instance = the instance_t that changed
// available = true  → sender is up and reachable; subscribe now
//             false → sender went down; subscriptions are automatically cleared
static void on_availability(vsomeip::service_t  service,
                            vsomeip::instance_t instance,
                            bool                available) {
    std::cout << "[RECEIVER] Service 0x" << std::hex << service
              << "/0x" << instance
              << (available ? " AVAILABLE — subscribing" : " GONE") << std::endl;

    if (available) {
        // subscribe(): activates the subscription for EVENTGROUP_ID.
        // vsomeip sends a SubscribeEventgroup SD message to the sender's IP.
        // The sender's SD daemon responds with SubscribeEventgroupAck.
        // After ACK, the sender starts delivering notify() messages to us.
        g_app->subscribe(SERVICE_ID, INSTANCE_ID, EVENTGROUP_ID);
    }
}

// ---------------------------------------------------------------------------
// on_message — fired by vsomeip each time a SOME/IP notification arrives
// ---------------------------------------------------------------------------
// msg: shared_ptr to vsomeip::message — contains:
//   get_service()   = source service_t
//   get_instance()  = source instance_t
//   get_method()    = for events this is the event_t (same value as event ID)
//   get_payload()   = vsomeip::payload with the raw byte buffer
static void on_message(const std::shared_ptr<vsomeip::message>& msg) {
    // get_payload() returns a shared_ptr<vsomeip::payload>
    auto payload = msg->get_payload();

    // get_data() returns const uint8_t* (raw bytes), get_length() returns size in bytes
    const vsomeip::byte_t* raw  = payload->get_data();
    const vsomeip::length_t len = payload->get_length();

    // Decode as a UTF-8 string — this works for our demo text payload.
    // In production this would go through LoLa/E2E deserialisation.
    std::string received(reinterpret_cast<const char*>(raw),
                         static_cast<std::size_t>(len));

    std::cout << "[RECEIVER] Event from 0x" << std::hex
              << msg->get_service() << "/0x" << msg->get_instance()
              << " event=0x" << msg->get_method()
              << " : " << received << std::endl;
}

// ---------------------------------------------------------------------------
// Signal handler
// ---------------------------------------------------------------------------
static void signal_handler(int /*sig*/) {
    g_running.store(false);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
int main() {
    std::signal(SIGINT,  signal_handler);
    std::signal(SIGTERM, signal_handler);

    // Runtime singleton — reads VSOMEIP_CONFIGURATION set by entrypoint_receiver.sh
    auto runtime = vsomeip::runtime::get();

    // Application name must match "applications[].name" in vsomeip_receiver.json.tmpl
    // so the local routing daemon can route messages to this process.
    g_app = runtime->create_application("vsomeip_receiver");

    if (!g_app->init()) {
        std::cerr << "[RECEIVER] vsomeip init() failed — check VSOMEIP_CONFIGURATION"
                  << std::endl;
        return 1;
    }

    // register_availability_handler: vsomeip calls this whenever the SD state of
    // SERVICE_ID/INSTANCE_ID changes on the network.
    // vsomeip::ANY_MAJOR / ANY_MINOR = match any version of the service (flexible).
    g_app->register_availability_handler(
        SERVICE_ID, INSTANCE_ID,
        on_availability,
        vsomeip::ANY_MAJOR, vsomeip::ANY_MINOR  // accept any service version
    );

    // register_message_handler: vsomeip calls this for every received SOME/IP message
    // matching (service, instance, method/event). For an event, method == event_id.
    // vsomeip::ANY_INSTANCE would accept any instance, but we're specific here.
    g_app->register_message_handler(SERVICE_ID, INSTANCE_ID, EVENT_ID, on_message);

    // request_service: tells the SD layer to actively search for SERVICE_ID/INSTANCE_ID.
    // Triggers sending FindService SD messages on the multicast channel.
    g_app->request_service(SERVICE_ID, INSTANCE_ID);

    // request_event: pre-declares the event before subscribe() is called.
    // Required by vsomeip3 to register internal routing tables.
    // Must be called BEFORE subscribe() (which happens in on_availability).
    std::set<vsomeip::eventgroup_t> groups;
    groups.insert(EVENTGROUP_ID);
    g_app->request_event(
        SERVICE_ID, INSTANCE_ID, EVENT_ID,
        groups,
        vsomeip::event_type_e::ET_EVENT   // plain event — not a field (no cached initial value)
    );

    std::cout << "[RECEIVER] Waiting for service 0x" << std::hex
              << SERVICE_ID << "/0x" << INSTANCE_ID << " ..." << std::endl;

    // start() is blocking — runs the vsomeip I/O event loop.
    // Unlike the sender (which needs to drive a publish loop), the receiver is
    // purely callback-driven, so we run start() directly in main thread.
    // We run it in a thread so we can check g_running and call stop().
    std::thread vsomeip_thread([&]() {
        g_app->start();
    });

    // Wait for shutdown signal (Ctrl-C or SIGTERM from docker stop)
    while (g_running.load()) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }

    std::cout << "[RECEIVER] Shutting down..." << std::endl;

    // Clean up subscriptions before stopping
    g_app->unsubscribe(SERVICE_ID, INSTANCE_ID, EVENTGROUP_ID);
    g_app->release_event(SERVICE_ID, INSTANCE_ID, EVENT_ID);
    g_app->release_service(SERVICE_ID, INSTANCE_ID);

    g_app->stop();
    vsomeip_thread.join();

    std::cout << "[RECEIVER] Done." << std::endl;
    return 0;
}
