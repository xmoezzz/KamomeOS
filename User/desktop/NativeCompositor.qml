// A real Qt Wayland server for the framebuffer output. KWin and Plasma remain
// separate upstream client processes; this file does not draw a desktop shell.
import QtQuick
import QtQuick.Window
import QtWayland.Compositor
import QtWayland.Compositor.XdgShell

WaylandCompositor {
    id: compositor
    socketName: bridgeSocketName
    useHardwareIntegrationExtension: false

    WaylandOutput {
        id: nativeOutput
        sizeFollowsWindow: true
        automaticFrameCallback: true
        window: Window {
            id: outputWindow
            objectName: "kamomeNativeOutput"
            width: bridgeWidth
            height: bridgeHeight
            color: "black"
            visible: true
            title: "Kamome native Wayland output"

            Item {
                anchors.fill: parent

                Repeater {
                    model: shellSurfaces
                    ShellSurfaceItem {
                        id: shellItem
                        shellSurface: modelData
                        output: nativeOutput
                        x: 0
                        y: 0
                        focusOnClick: true
                        autoCreatePopupItems: true
                        visible: surface !== null && surface.hasContent
                        onSurfaceChanged: {
                            if (surface !== null)
                                takeFocus()
                        }
                        onSurfaceDestroyed: shellSurfaces.remove(index)
                        Connections {
                            target: shellItem.surface
                            function onHasContentChanged() {
                                if (shellItem.surface !== null && shellItem.surface.hasContent)
                                    shellItem.takeFocus()
                            }
                        }
                    }
                }

                // This displays the client's wl_pointer cursor surface, including
                // its hotspot and drag icon, rather than synthesizing a cursor.
                WaylandCursorItem {
                    seat: compositor.defaultSeat
                    output: nativeOutput
                    x: bridgeCursorPosition.x
                    y: bridgeCursorPosition.y
                    z: 10000
                }
            }
        }
    }

    XdgShell {
        onToplevelCreated: (toplevel, xdgSurface) => {
            shellSurfaces.append({ shellSurface: xdgSurface })
            // The physical output is owned by one native client (normally KWin).
            // Qt supplies configure/ack, popups, frame callbacks and buffer release.
            toplevel.sendFullscreen(Qt.size(outputWindow.width, outputWindow.height))
        }
    }

    ListModel { id: shellSurfaces }
}
