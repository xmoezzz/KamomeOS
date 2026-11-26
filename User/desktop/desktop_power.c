#include <dbus/dbus.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define BUS_NAME "org.freedesktop.login1"
#define MANAGER "org.freedesktop.login1.Manager"
#define OBJECT_PATH "/org/freedesktop/login1"

static DBusMessage *get_property(DBusMessage *request)
{
    const char *interface_name;
    const char *property;
    if (!dbus_message_get_args(request, NULL, DBUS_TYPE_STRING, &interface_name,
                               DBUS_TYPE_STRING, &property, DBUS_TYPE_INVALID)) {
        return dbus_message_new_error(request, DBUS_ERROR_INVALID_ARGS, "Get expects an interface and a property");
    }
    if (strcmp(interface_name, MANAGER)) {
        return dbus_message_new_error(request, DBUS_ERROR_UNKNOWN_INTERFACE, "Unknown power interface");
    }

    // Kamome has no pending reboot to firmware setup or a boot loader menu.
    const dbus_bool_t firmware = FALSE;
    const dbus_uint64_t boot_loader = UINT64_MAX;
    const void *value;
    const char *signature;
    if (!strcmp(property, "RebootToFirmwareSetup")) {
        value = &firmware;
        signature = DBUS_TYPE_BOOLEAN_AS_STRING;
    } else if (!strcmp(property, "RebootToBootLoaderMenu")) {
        value = &boot_loader;
        signature = DBUS_TYPE_UINT64_AS_STRING;
    } else {
        return dbus_message_new_error(request, DBUS_ERROR_UNKNOWN_PROPERTY, "Unknown power property");
    }

    DBusMessage *reply = dbus_message_new_method_return(request);
    if (!reply) return NULL;
    DBusMessageIter body;
    DBusMessageIter variant = DBUS_MESSAGE_ITER_INIT_CLOSED;
    dbus_message_iter_init_append(reply, &body);
    if (!dbus_message_iter_open_container(&body, DBUS_TYPE_VARIANT, signature, &variant) ||
        !dbus_message_iter_append_basic(&variant, signature[0], value) ||
        !dbus_message_iter_close_container(&body, &variant)) {
        dbus_message_iter_abandon_container_if_open(&body, &variant);
        dbus_message_unref(reply);
        return NULL;
    }
    return reply;
}

static DBusMessage *dispatch(DBusConnection *bus, DBusMessage *request)
{
    const char *method = dbus_message_get_member(request);
    if (dbus_message_has_path(request, OBJECT_PATH) &&
        dbus_message_is_method_call(request, DBUS_INTERFACE_PROPERTIES, "Get")) {
        return get_property(request);
    }
    if (!method || !dbus_message_has_path(request, OBJECT_PATH) ||
        !dbus_message_has_interface(request, MANAGER)) {
        return dbus_message_new_error(request, DBUS_ERROR_UNKNOWN_METHOD, "Unknown power method");
    }

    if (!strcmp(method, "PowerOff")) {
        if (!dbus_message_has_signature(request, "b")) {
            return dbus_message_new_error(request, DBUS_ERROR_INVALID_ARGS, "PowerOff expects a boolean");
        }
        const char *sender = dbus_message_get_sender(request);
        if (!sender || dbus_bus_get_unix_user(bus, sender, NULL) != 0) {
            return dbus_message_new_error(request, DBUS_ERROR_ACCESS_DENIED, "PowerOff requires root");
        }
        // Kamome init handles SIGUSR2 through its normal shutdown path.
        if (kill(1, SIGUSR2) != 0) {
            return dbus_message_new_error(request, DBUS_ERROR_FAILED, "Could not signal Kamome init");
        }
        return dbus_message_new_method_return(request);
    }

    if (!strcmp(method, "CanPowerOff") || !strcmp(method, "CanReboot") ||
        !strcmp(method, "CanSuspend") || !strcmp(method, "CanHibernate") ||
        !strcmp(method, "CanHybridSleep") || !strcmp(method, "CanSuspendThenHibernate")) {
        if (!dbus_message_has_signature(request, "")) {
            return dbus_message_new_error(request, DBUS_ERROR_INVALID_ARGS, "Capability queries take no arguments");
        }
        const char *sender = dbus_message_get_sender(request);
        const char *answer = !strcmp(method, "CanPowerOff") && sender &&
            dbus_bus_get_unix_user(bus, sender, NULL) == 0 ? "yes" : "no";
        DBusMessage *reply = dbus_message_new_method_return(request);
        if (reply && !dbus_message_append_args(reply, DBUS_TYPE_STRING, &answer, DBUS_TYPE_INVALID)) {
            dbus_message_unref(reply);
            return NULL;
        }
        return reply;
    }
    return dbus_message_new_error(request, DBUS_ERROR_UNKNOWN_METHOD, "Unknown power method");
}

int main(void)
{
    DBusError error = DBUS_ERROR_INIT;
    DBusConnection *bus = dbus_bus_get(DBUS_BUS_SESSION, &error);
    if (!bus || dbus_bus_request_name(bus, BUS_NAME, DBUS_NAME_FLAG_DO_NOT_QUEUE, &error) !=
                DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER) {
        fprintf(stderr, "Kamome desktop power: %s\n", error.message ? error.message : "name already owned");
        dbus_error_free(&error);
        if (bus) dbus_connection_unref(bus);
        return 1;
    }

    while (dbus_connection_read_write(bus, -1)) {
        DBusMessage *request;
        while ((request = dbus_connection_pop_message(bus)) != NULL) {
            if (dbus_message_get_type(request) == DBUS_MESSAGE_TYPE_METHOD_CALL) {
                DBusMessage *reply = dispatch(bus, request);
                if (reply) {
                    dbus_connection_send(bus, reply, NULL);
                    dbus_message_unref(reply);
                }
            }
            dbus_message_unref(request);
        }
    }
    dbus_connection_unref(bus);
    return 0;
}
