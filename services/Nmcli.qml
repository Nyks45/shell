pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.utils

Singleton {
    id: root

    readonly property bool testSession: Quickshell.env("CAELESTIA_POLKIT_DEMO") === "1"
    property bool netdReady: false
    property int _netdReqId: 0
    property var _netdPending: ({})
    property bool _scanningState: false

    property var deviceStatus: null
    property var wirelessInterfaces: []
    property var ethernetInterfaces: []
    property bool isConnected: false
    readonly property bool connecting: wirelessInterfaces.some(i => isConnectingState(i.state))
    property string activeInterface: ""
    property string activeConnection: ""
    property bool wifiEnabled: true
    readonly property bool scanning: root._scanningState || rescanProc.running
    readonly property list<AccessPoint> networks: []
    readonly property AccessPoint active: networks.find(n => n.active) ?? null
    property list<string> savedConnections: []
    property list<string> savedConnectionSsids: []
    // Every saved Wi-Fi profile: { ssid, uuid, id }. A profile may have another name than its network
    property var savedProfiles: []
    // The network whose password field is open in the lists, what is typed there, and whether it was wrong
    property string passwordWanted: ""
    property string passwordText: ""
    property bool passwordWrong: false
    // Being joined by a tap just now (nmcli hasn't answered yet)
    property string joining: ""
    // Map of saved Wi-Fi SSID (lowercased) -> security type
    property var savedConnectionSecurity: ({})

    property var wifiConnectionQueue: []
    property int currentSsidQueryIndex: 0
    property var wirelessDeviceDetails: null
    property var ethernetDeviceDetails: null
    property string ethernetDataUsage: ""
    // Link speed of the active ethernet interface (from sysfs), e.g. "1 Gbps".
    property string ethernetSpeed: ""
    readonly property list<EthernetDevice> ethernetDevices: []
    readonly property EthernetDevice activeEthernet: ethernetDevices.find(d => d.connected) ?? null
    // True when at least one wired device has a carrier (cable plugged in).
    // nmcli reports "unavailable" for ethernet NICs with no link, so we treat
    // anything other than that as a usable connection.
    readonly property bool hasAvailableEthernet: ethernetDevices.some(d => d.state !== "unavailable")
    readonly property bool hasWifiHardware: wirelessInterfaces.length > 0
    property list<var> activeProcesses: []

    // Constants
    readonly property string deviceTypeWifi: "wifi"
    readonly property string deviceTypeEthernet: "ethernet"
    readonly property string connectionTypeWireless: "802-11-wireless"
    readonly property string nmcliCommandDevice: "device"
    readonly property string nmcliCommandConnection: "connection"
    readonly property string nmcliCommandWifi: "wifi"
    readonly property string nmcliCommandRadio: "radio"
    readonly property string deviceStatusFields: "DEVICE,TYPE,STATE,CONNECTION"
    readonly property string connectionListFields: "NAME,TYPE"
    readonly property string wirelessSsidField: "802-11-wireless.ssid"
    readonly property string networkListFields: "SSID,SIGNAL,SECURITY"
    readonly property string networkDetailFields: "ACTIVE,SIGNAL,FREQ,SSID,BSSID,SECURITY"
    readonly property string securityKeyMgmt: "802-11-wireless-security.key-mgmt"
    readonly property string securityPsk: "802-11-wireless-security.psk"
    readonly property string connectionParamIfname: "ifname"
    readonly property string connectionParamPassword: "password"

    signal networkChanged()

    function detectPasswordRequired(error: string): bool {
        if (!error || error.length === 0) {
            return false;
        }

        return (error.includes("Secrets were required") || error.includes("Secrets were required, but not provided") || error.includes("No secrets provided") || error.includes("802-11-wireless-security.psk") || error.includes("password for") || (error.includes("password") && !error.includes("Connection activated") && !error.includes("successfully")) || (error.includes("Secrets") && !error.includes("Connection activated") && !error.includes("successfully")) || (error.includes("802.11") && !error.includes("Connection activated") && !error.includes("successfully"))) && !error.includes("Connection activated") && !error.includes("successfully");
    }

    function parseNetworkOutput(output: string): list<var> {
        if (!output || output.length === 0) {
            return [];
        }

        const PLACEHOLDER = "STRINGWHICHHOPEFULLYWONTBEUSED";
        const rep = new RegExp("\\\\:", "g");
        const rep2 = new RegExp(PLACEHOLDER, "g");

        const allNetworks = output.trim().split("\n").filter(line => line && line.length > 0).map(n => {
            const net = n.replace(rep, PLACEHOLDER).split(":");
            return {
                active: net[0] === "yes",
                strength: parseInt(net[1] || "0", 10) || 0,
                frequency: parseInt(net[2] || "0", 10) || 0,
                ssid: (net[3]?.replace(rep2, ":") ?? "").trim(),
                bssid: (net[4]?.replace(rep2, ":") ?? "").trim(),
                security: (net[5] ?? "").trim()
            };
        }).filter(n => n.ssid && n.ssid.length > 0);

        return allNetworks;
    }

    function deduplicateNetworks(networks: list<var>): list<var> {
        if (!networks || networks.length === 0) {
            return [];
        }

        const networkMap = new Map();
        for (const network of networks) {
            const existing = networkMap.get(network.ssid);
            if (!existing) {
                networkMap.set(network.ssid, network);
            } else {
                if (network.active && !existing.active) {
                    networkMap.set(network.ssid, network);
                } else if (!network.active && !existing.active) {
                    if (network.strength > existing.strength) {
                        networkMap.set(network.ssid, network);
                    }
                }
            }
        }

        return Array.from(networkMap.values());
    }

    function isConnectionCommand(command: list<string>): bool {
        if (!command || command.length === 0) {
            return false;
        }

        return command.includes(root.nmcliCommandWifi) || command.includes(root.nmcliCommandConnection);
    }

    function parseDeviceStatusOutput(output: string, filterType: string): list<var> {
        if (!output || output.length === 0) {
            return [];
        }

        const interfaces = [];
        const lines = output.trim().split("\n");

        for (const line of lines) {
            const parts = line.split(":");
            if (parts.length >= 2) {
                const deviceType = parts[1];
                let shouldInclude = false;

                if (filterType === root.deviceTypeWifi && deviceType === root.deviceTypeWifi) {
                    shouldInclude = true;
                } else if (filterType === root.deviceTypeEthernet && deviceType === root.deviceTypeEthernet) {
                    shouldInclude = true;
                } else if (filterType === "both" && (deviceType === root.deviceTypeWifi || deviceType === root.deviceTypeEthernet)) {
                    shouldInclude = true;
                }

                if (shouldInclude) {
                    interfaces.push({
                        device: parts[0] || "",
                        type: parts[1] || "",
                        state: parts[2] || "",
                        connection: parts[3] || ""
                    });
                }
            }
        }

        return interfaces;
    }

    function isConnectedState(state: string): bool {
        if (!state || state.length === 0) {
            return false;
        }

        return state === "100 (connected)" || state === "connected" || state.startsWith("connected");
    }

    function isConnectingState(state: string): bool {
        return !!state && state.startsWith("connecting");
    }

    function connectingSsid(): string {
        const iface = root.wirelessInterfaces.find(i => isConnectingState(i.state));
        return iface ? iface.connection : "";
    }

    function delayCall(ms: int, fn: var): void {
        const t = delayTimerComp.createObject(root, {
            interval: ms,
            cb: fn
        });
        if (t)
            t.start();
    }

    function executeCommand(args: list<string>, callback: var): void {
        const proc = commandProc.createObject(root);
        proc.cmdArgs = ["nmcli", ...args];
        proc.callback = callback;

        activeProcesses.push(proc);

        proc.processFinished.connect(() => {
            const index = activeProcesses.indexOf(proc);
            if (index >= 0) {
                activeProcesses.splice(index, 1);
            }
        });

        Qt.callLater(() => {
            proc.exec(proc.cmdArgs);
        });
    }

    function getDeviceStatus(callback: var): void {
        executeCommand(["-t", "-f", root.deviceStatusFields, root.nmcliCommandDevice, "status"], result => {
            if (callback)
                callback(result.output);
        });
    }

    function formatEthernetSpeed(mbit: var): string {
        if (mbit === null || mbit === undefined || isNaN(mbit) || mbit <= 0)
            return "";
        if (mbit >= 1000) {
            const gbps = mbit / 1000;
            // TRANSLATORS: %1 = a number
            return Tr.tr("%1 Gbps").arg(Number.isInteger(gbps) ? gbps : gbps.toFixed(1));
        }
        // TRANSLATORS: %1 = a number
        return Tr.tr("%1 Mbps").arg(mbit);
    }

    function sendNetd(cmdObj: var, callback: var): bool {
        if (!netdProc.running || root.testSession)
            return false;
        const id = ++root._netdReqId;
        if (callback) {
            const pending = Object.assign({}, root._netdPending);
            pending[id] = callback;
            root._netdPending = pending;
        }
        const payload = Object.assign({ id: id }, cmdObj);
        netdProc.write(JSON.stringify(payload) + "\n");
        return true;
    }

    function syncNetworksList(networks: list<var>): void {
        const rNetworks = root.networks;

        const newMap = new Map();
        for (const n of networks)
            newMap.set(`${n.frequency}:${n.ssid}:${n.bssid}`, n);

        for (let i = rNetworks.length - 1; i >= 0; i--) {
            const rn = rNetworks[i];
            const key = `${rn.frequency}:${rn.ssid}:${rn.bssid}`;
            if (!newMap.has(key)) {
                rNetworks.splice(i, 1);
                rn.destroy();
            }
        }

        const existingMap = new Map();
        for (const rn of rNetworks)
            existingMap.set(`${rn.frequency}:${rn.ssid}:${rn.bssid}`, rn);

        for (const [key, network] of newMap) {
            const match = existingMap.get(key);
            if (match) {
                match.lastIpcObject = network;
            } else {
                rNetworks.push(apComp.createObject(root, {
                    lastIpcObject: network
                }));
            }
        }
    }

    function applySnapshot(data: var): void {
        if (!data)
            return;
        root.wifiEnabled = !!data.wifiEnabled;
        root.isConnected = !!data.isConnected;
        root.activeInterface = data.activeInterface || "";
        root.activeConnection = data.activeConnection || "";
        root.wirelessInterfaces = data.wirelessInterfaces || [];
        root.ethernetInterfaces = data.ethernetInterfaces || [];
        syncEthernetDevices(data.ethernetDevices || []);
        syncNetworksList(data.networks || []);
        root.savedConnections = data.savedConnections || [];
        root.savedConnectionSsids = data.savedConnectionSsids || [];
        root.savedConnectionSecurity = data.savedConnectionSecurity || ({});
        root.savedProfiles = data.savedProfiles || [];
        root.wirelessDeviceDetails = data.wirelessDeviceDetails || null;
        root.ethernetDeviceDetails = data.ethernetDeviceDetails || null;
        root.ethernetSpeed = formatEthernetSpeed(data.ethernetSpeedMbps);
        root.ethernetDataUsage = typeof data.ethernetBytes === "number" ? Units.formatBytes(data.ethernetBytes) : "";
    }

    function getWirelessInterfaces(callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.wirelessInterfaces);
            return;
        }
        executeCommand(["-t", "-f", root.deviceStatusFields, root.nmcliCommandDevice, "status"], result => {
            const interfaces = parseDeviceStatusOutput(result.output, root.deviceTypeWifi);
            root.wirelessInterfaces = interfaces;
            if (callback)
                callback(interfaces);
        });
    }

    function getEthernetInterfaces(callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.ethernetInterfaces);
            return;
        }
        executeCommand(["-t", "-f", root.deviceStatusFields, root.nmcliCommandDevice, "status"], result => {
            const interfaces = parseDeviceStatusOutput(result.output, root.deviceTypeEthernet);
            const applyInterfaces = filtered => {
                const devices = filtered.map(iface => ({
                            interface: iface.device,
                            type: iface.type,
                            state: iface.state,
                            connection: iface.connection,
                            connected: isConnectedState(iface.state),
                            ipAddress: "",
                            gateway: "",
                            dns: [],
                            subnet: "",
                            macAddress: "",
                            speed: ""
                        }));

                root.ethernetInterfaces = filtered;
                syncEthernetDevices(devices);
                if (callback)
                    callback(filtered);
            };

            if (interfaces.length === 0) {
                applyInterfaces([]);
                return;
            }

            // NetworkManager reports container/VM veth pairs (Docker, Podman,
            // etc.) as type "ethernet" too, so they'd show up here like real
            // connections. A physical NIC always has
            // /sys/class/net/<iface>/device; veth/bridge/tun interfaces
            // never do, so that's how we tell them apart.
            const proc = physicalCheckProc.createObject(root);
            proc.callback = result => {
                if (!result.success) {
                    console.warn(lc, `Failed to classify ethernet interfaces (exited: ${result.exitCode}); keeping the unfiltered list.`);
                    applyInterfaces(interfaces);
                    return;
                }

                const physicalSet = result.output.trim().split("\n").filter(l => l.length > 0);
                const filtered = interfaces.filter(iface => physicalSet.includes(iface.device));

                applyInterfaces(filtered);
            };

            proc.exec(["sh", "-c", 'test -d /sys/class/net || exit 1; for i do [ -e "/sys/class/net/$i/device" ] && printf "%s\\n" "$i"; done; exit 0', "sh", ...interfaces.map(iface => iface.device)]);
        });
    }

    // Sync a list of ethernet devices to the existing device list. Same logic as getNetworks
    function syncEthernetDevices(devices: list<var>): void {
        const rDevices = root.ethernetDevices;

        const newMap = new Map();
        for (const d of devices)
            newMap.set(d.interface, d);

        for (let i = rDevices.length - 1; i >= 0; i--) {
            if (!newMap.has(rDevices[i].iface)) {
                const removed = rDevices.splice(i, 1)[0];
                removed.destroy();
            }
        }

        const existingMap = new Map();
        for (const rd of rDevices)
            existingMap.set(rd.iface, rd);

        for (const [iface, data] of newMap) {
            const match = existingMap.get(iface);
            if (match)
                match.lastIpcObject = data;
            else
                rDevices.push(ethComp.createObject(root, {
                    lastIpcObject: data
                }));
        }
    }

    function connectEthernet(connectionName: string, interfaceName: string, callback: var): void {
        if (connectionName && connectionName.length > 0) {
            executeCommand([root.nmcliCommandConnection, "up", connectionName], result => {
                if (result.success) {
                    delayCall(500, () => {
                        getEthernetInterfaces(() => {});
                        if (interfaceName && interfaceName.length > 0) {
                            delayCall(1000, () => {
                                getEthernetDeviceDetails(interfaceName, () => {});
                            });
                        }
                    });
                }
                if (callback)
                    callback(result);
            });
        } else if (interfaceName && interfaceName.length > 0) {
            executeCommand([root.nmcliCommandDevice, "connect", interfaceName], result => {
                if (result.success) {
                    delayCall(500, () => {
                        getEthernetInterfaces(() => {});
                        delayCall(1000, () => {
                            getEthernetDeviceDetails(interfaceName, () => {});
                        });
                    });
                }
                if (callback)
                    callback(result);
            });
        } else {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "No connection name or interface specified",
                    exitCode: -1
                });
        }
    }

    function disconnectEthernet(connectionName: string, callback: var): void {
        if (!connectionName || connectionName.length === 0) {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "No connection name specified",
                    exitCode: -1
                });
            return;
        }

        executeCommand([root.nmcliCommandConnection, "down", connectionName], result => {
            if (result.success) {
                root.ethernetDeviceDetails = null;
                delayCall(500, () => {
                    getEthernetInterfaces(() => {});
                });
            }
            if (callback)
                callback(result);
        });
    }

    function getAllInterfaces(callback: var): void {
        executeCommand(["-t", "-f", root.deviceStatusFields, root.nmcliCommandDevice, "status"], result => {
            const interfaces = parseDeviceStatusOutput(result.output, "both");
            if (callback)
                callback(interfaces);
        });
    }

    function isInterfaceConnected(interfaceName: string, callback: var): void {
        executeCommand([root.nmcliCommandDevice, "status"], result => {
            const lines = result.output.trim().split("\n");
            for (const line of lines) {
                const parts = line.split(/\s+/);
                if (parts.length >= 3 && parts[0] === interfaceName) {
                    const connected = isConnectedState(parts[2]);
                    if (callback)
                        callback(connected);
                    return;
                }
            }
            if (callback)
                callback(false);
        });
    }

    function activateConnection(connectionName: string, callback: var): void {
        executeCommand([root.nmcliCommandConnection, "up", connectionName], result => {
            if (callback)
                callback(result);
        });
    }

    // Joins a network: with its saved profile, with a password just typed, or as a new one. nmcli waits for the
    // outcome itself. The present connection isn't cut first: NetworkManager changes over, and goes back to it when
    // the new one fails. For a new one nmcli makes the profile, with the network's own security (WPA2 or WPA3).
    // callback({ success, needsPassword, error })
    function join(ssid: string, password: string, hidden: bool, callback: var): void {
        const uuid = profilesFor(ssid)[0]?.uuid ?? "";
        const wait = ["-w", "45"];
        root.joining = ssid;
        const done = result => {
            loadSavedConnections(() => {});
            getNetworks(() => {});
            callback?.(result);
            // (after the answer: the lists hold still from the tap until the password field is open)
            if (root.joining === ssid)
                root.joining = "";
        };
        if (uuid && !password) {
            executeCommand([...wait, root.nmcliCommandConnection, "up", uuid], done);
        } else if (uuid) {
            const setPsk = psk => [root.nmcliCommandConnection, "modify", uuid, "802-11-wireless-security.psk-flags", "0", root.securityPsk, psk];
            executeCommand(["-s", "-g", root.securityPsk, root.nmcliCommandConnection, "show", uuid], old => {
                executeCommand(setPsk(password), changed => {
                    if (!changed.success) {
                        done(changed);
                        return;
                    }
                    executeCommand([...wait, root.nmcliCommandConnection, "up", uuid], result => {
                        // Mistyped, or out of reach: the one that was saved stays
                        const before = old.output.replace(/\n$/, "");
                        if (!result.success && before)
                            executeCommand(setPsk(before), () => done(result));
                        else
                            done(result);
                    });
                });
            });
        } else {
            const cmd = [...wait, root.nmcliCommandDevice, root.nmcliCommandWifi, "connect", ssid];
            if (password)
                cmd.push(root.connectionParamPassword, password);
            if (hidden)
                cmd.push("hidden", "yes");
            executeCommand(cmd, result => {
                if (result.success) {
                    done(result);
                    return;
                }
                // Not kept when it didn't work. None was saved before, so what there is now is ours
                delayCall(500, () => loadSavedConnections(() => {
                    if (profilesFor(ssid).length > 0)
                        forgetNetwork(ssid, () => done(result));
                    else
                        done(result);
                }));
            });
        }
    }

    function profilesFor(ssid: string): var {
        const wanted = ssid.toLowerCase().trim();
        return wanted ? root.savedProfiles.filter(p => p.ssid.toLowerCase().trim() === wanted) : [];
    }

    // What nmcli should be given for a network's saved profile
    function profileFor(ssid: string): string {
        return profilesFor(ssid)[0]?.uuid ?? ssid;
    }

    // Deletes every saved profile of a network
    function forgetNetwork(ssid: string, callback: var): void {
        const uuids = profilesFor(ssid).map(p => p.uuid);
        if (uuids.length === 0) {
            callback?.({
                success: false,
                output: "",
                error: "No saved profile",
                exitCode: -1
            });
            return;
        }
        executeCommand([root.nmcliCommandConnection, "delete", ...uuids], result => {
            if (result.success)
                delayCall(500, () => loadSavedConnections(() => {}));
            callback?.(result);
        });
    }

    function loadSavedConnections(callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.savedConnectionSsids);
            return;
        }
        executeCommand(["-t", "-f", root.connectionListFields, root.nmcliCommandConnection, "show"], result => {
            if (!result.success) {
                root.savedConnections = [];
                root.savedConnectionSsids = [];
                root.savedConnectionSecurity = {};
                if (callback)
                    callback([]);
                return;
            }

            parseConnectionList(result.output, callback);
        });
    }

    function parseConnectionList(output: string, callback: var): void {
        const lines = output.trim().split("\n").filter(line => line.length > 0);
        const wifiConnections = [];
        const connections = [];

        for (const line of lines) {
            const parts = line.split(":");
            if (parts.length >= 2) {
                const name = parts[0];
                const type = parts[1];
                connections.push(name);

                if (type === root.connectionTypeWireless) {
                    wifiConnections.push(name);
                }
            }
        }

        root.savedConnections = connections;

        root.savedConnectionSecurity = {};
        root.savedProfiles = [];

        if (wifiConnections.length > 0) {
            root.wifiConnectionQueue = wifiConnections;
            root.currentSsidQueryIndex = 0;
            root.savedConnectionSsids = [];
            queryNextSsid(callback);
        } else {
            root.savedConnectionSsids = [];
            root.wifiConnectionQueue = [];
            if (callback)
                callback(root.savedConnectionSsids);
        }
    }

    function queryNextSsid(callback: var): void {
        if (root.currentSsidQueryIndex < root.wifiConnectionQueue.length) {
            const connectionName = root.wifiConnectionQueue[root.currentSsidQueryIndex];
            root.currentSsidQueryIndex++;

            executeCommand(["-t", "-f", `${root.wirelessSsidField},${root.securityKeyMgmt}`, root.nmcliCommandConnection, "show", connectionName], result => {
                if (result.success) {
                    processSsidOutput(result.output, connectionName);
                }
                queryNextSsid(callback);
            });
        } else {
            root.wifiConnectionQueue = [];
            root.currentSsidQueryIndex = 0;
            if (callback)
                callback(root.savedConnectionSsids);
        }
    }

    function processSsidOutput(output: string, profile: string): void {
        const ssidPrefix = "802-11-wireless.ssid:";
        const keyMgmtPrefix = `${root.securityKeyMgmt}:`;

        let ssid = "";
        let keyMgmt = "";
        for (const line of output.trim().split("\n")) {
            if (line.startsWith(ssidPrefix))
                ssid = line.substring(ssidPrefix.length).trim();
            else if (line.startsWith(keyMgmtPrefix))
                keyMgmt = line.substring(keyMgmtPrefix.length).trim();
        }

        if (!ssid || ssid.length === 0)
            return;

        const ssidLower = ssid.toLowerCase();
        root.savedProfiles = [...root.savedProfiles,
            {
                ssid,
                uuid: profile,
                id: profile
            }
        ];

        const exists = root.savedConnectionSsids.some(s => s && s.toLowerCase() === ssidLower);
        if (!exists) {
            const newList = root.savedConnectionSsids.slice();
            newList.push(ssid);
            root.savedConnectionSsids = newList;
        }

        const security = Object.assign({}, root.savedConnectionSecurity);
        security[ssidLower] = keyMgmt;
        root.savedConnectionSecurity = security;
    }

    function securityLabel(keyMgmt: string): string {
        switch ((keyMgmt || "").trim().toLowerCase()) {
        case "":
        case "none":
            return Tr.trCtx("Open", "wifi security type");
        case "sae":
            return "WPA3";
        case "wpa-psk":
            return "WPA2";
        case "wpa-eap":
        case "wpa-eap-suite-b-192":
            return Tr.tr("Enterprise");
        case "owe":
            return Tr.tr("Enhanced Open");
        case "ieee8021x":
            return "802.1X";
        default:
            return keyMgmt.trim();
        }
    }

    // Cached security label for a saved SSID, or "" if unknown (e.g. not loaded).
    function savedSecurityFor(ssid: string): string {
        if (!ssid || ssid.length === 0)
            return "";
        return root.savedConnectionSecurity[ssid.toLowerCase().trim()] || "";
    }

    function hasSavedProfile(ssid: string): bool {
        const wanted = (ssid ?? "").toLowerCase().trim();
        return wanted !== "" && (root.active?.ssid.toLowerCase().trim() === wanted || root.savedConnectionSsids.some(n => n.toLowerCase().trim() === wanted));
    }

    // Reads whether a saved connection auto-connects.
    function getAutoconnect(connectionName: string, callback: var): void {
        if (!connectionName || connectionName.length === 0) {
            if (callback)
                callback(true);
            return;
        }
        executeCommand(["-t", "-f", "connection.autoconnect", root.nmcliCommandConnection, "show", connectionName], result => {
            let auto = true;
            if (result.success) {
                const line = result.output.trim();
                const idx = line.indexOf(":");
                if (idx >= 0)
                    auto = line.slice(idx + 1).trim() !== "no";
            }
            if (callback)
                callback(auto);
        });
    }

    // Toggles auto-connect for a saved connection. The password stays saved either way
    // (psk-flags 0 undoes the "always ask" that turning it off used to set).
    function setAutoconnect(connectionName: string, enabled: bool, callback: var): void {
        if (!connectionName || connectionName.length === 0) {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "No connection specified",
                    exitCode: -1
                });
            return;
        }

        let cmd = [root.nmcliCommandConnection, "modify", connectionName, "connection.autoconnect", enabled ? "yes" : "no"];

        if (enabled) {
            cmd.push("802-11-wireless-security.psk-flags", "0");
        }

        executeCommand(cmd, result => {
            // For open networks the security fields don't exist; nmcli then
            // errors. Retry with just the autoconnect change so it still works.
            if (!result.success && result.error && (result.error.includes("802-11-wireless-security") || result.error.includes("is not a valid property") || result.error.includes("Error: invalid"))) {
                executeCommand([root.nmcliCommandConnection, "modify", connectionName, "connection.autoconnect", enabled ? "yes" : "no"], retryResult => {
                    if (callback)
                        callback(retryResult);
                });
                return;
            }
            if (callback)
                callback(result);
        });
    }

    function disconnect(interfaceName: string, callback: var): void {
        if (interfaceName && interfaceName.length > 0) {
            executeCommand([root.nmcliCommandDevice, "disconnect", interfaceName], result => {
                if (callback)
                    callback(result.success ? result.output : "");
            });
        } else {
            executeCommand([root.nmcliCommandDevice, "disconnect", root.deviceTypeWifi], result => {
                if (callback)
                    callback(result.success ? result.output : "");
            });
        }
    }

    function disconnectFromNetwork(): void {
        if (active && active.ssid) {
            // (a profile may have another name than its network)
            const profile = root.wirelessInterfaces.find(i => isConnectedState(i.state))?.connection || active.ssid;
            executeCommand([root.nmcliCommandConnection, "down", profile], result => {
                if (result.success) {
                    getNetworks(() => {});
                }
            });
        } else {
            executeCommand([root.nmcliCommandDevice, "disconnect", root.deviceTypeWifi], result => {
                if (result.success) {
                    getNetworks(() => {});
                }
            });
        }
    }

    function getDeviceDetails(interfaceName: string, callback: var): void {
        executeCommand([root.nmcliCommandDevice, "show", interfaceName], result => {
            if (callback)
                callback(result.output);
        });
    }

    function refreshStatus(callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback({
                    connected: root.isConnected,
                    interface: root.activeInterface,
                    connection: root.activeConnection
                });
            return;
        }
        getDeviceStatus(output => {
            const lines = output.trim().split("\n");
            let connected = false;
            let activeIf = "";
            let activeConn = "";

            for (const line of lines) {
                const parts = line.split(":");
                if (parts.length >= 4) {
                    const state = parts[2] || "";
                    if (isConnectedState(state)) {
                        connected = true;
                        activeIf = parts[0] || "";
                        activeConn = parts[3] || "";
                        break;
                    }
                }
            }

            root.isConnected = connected;
            root.activeInterface = activeIf;
            root.activeConnection = activeConn;

            if (callback)
                callback({
                    connected,
                    interface: activeIf,
                    connection: activeConn
                });
        });
    }

    function bringInterfaceUp(interfaceName: string, callback: var): void {
        if (interfaceName && interfaceName.length > 0) {
            executeCommand([root.nmcliCommandDevice, "connect", interfaceName], result => {
                if (callback) {
                    callback(result);
                }
            });
        } else {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "No interface specified",
                    exitCode: -1
                });
        }
    }

    function bringInterfaceDown(interfaceName: string, callback: var): void {
        if (interfaceName && interfaceName.length > 0) {
            executeCommand([root.nmcliCommandDevice, "disconnect", interfaceName], result => {
                if (callback) {
                    callback(result);
                }
            });
        } else {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "No interface specified",
                    exitCode: -1
                });
        }
    }

    function scanWirelessNetworks(interfaceName: string, callback: var): void {
        let cmd = [root.nmcliCommandDevice, root.nmcliCommandWifi, "rescan"];
        if (interfaceName && interfaceName.length > 0) {
            cmd.push(root.connectionParamIfname, interfaceName);
        }
        executeCommand(cmd, result => {
            if (callback) {
                callback(result);
            }
        });
    }

    function rescanWifi(): void {
        if (!sendNetd({ cmd: "rescan" }, null))
            rescanProc.running = true;
    }

    function enableWifi(enabled: bool, callback: var): void {
        if (sendNetd({ cmd: "enableWifi", enabled: !!enabled }, msg => {
            if (callback)
                callback({
                    success: !!msg.ok,
                    output: "",
                    error: msg.error || "",
                    exitCode: msg.ok ? 0 : 1
                });
        }))
            return;
        const cmd = enabled ? "on" : "off";
        executeCommand([root.nmcliCommandRadio, root.nmcliCommandWifi, cmd], result => {
            if (result.success) {
                getWifiStatus(status => {
                    root.wifiEnabled = status;
                    if (callback)
                        callback(result);
                });
            } else {
                if (callback)
                    callback(result);
            }
        });
    }

    function toggleWifi(callback: var): void {
        const newState = !root.wifiEnabled;
        enableWifi(newState, callback);
    }

    function getWifiStatus(callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.wifiEnabled);
            return;
        }
        executeCommand([root.nmcliCommandRadio, root.nmcliCommandWifi], result => {
            if (result.success) {
                const enabled = result.output.trim() === "enabled";
                root.wifiEnabled = enabled;
                if (callback)
                    callback(enabled);
            } else {
                if (callback)
                    callback(root.wifiEnabled);
            }
        });
    }

    function findNetwork(ssid: string): var {
        return networks.find(n => n.ssid === ssid) ?? null;
    }

    function getNetworks(callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.networks);
            return;
        }
        executeCommand(["-g", root.networkDetailFields, "d", "w"], result => {
            if (!result.success) {
                if (callback)
                    callback([]);
                return;
            }

            const allNetworks = parseNetworkOutput(result.output);
            const networks = deduplicateNetworks(allNetworks);
            syncNetworksList(networks);

            if (callback)
                callback(root.networks);
            });
    }

    function getWirelessSSIDs(interfaceName: string, callback: var): void {
        let cmd = ["-t", "-f", root.networkListFields, root.nmcliCommandDevice, root.nmcliCommandWifi, "list"];
        if (interfaceName && interfaceName.length > 0) {
            cmd.push(root.connectionParamIfname, interfaceName);
        }
        executeCommand(cmd, result => {
            if (!result.success) {
                if (callback)
                    callback([]);
                return;
            }

            const ssids = [];
            const lines = result.output.trim().split("\n");
            const seenSSIDs = new Set();

            for (const line of lines) {
                if (!line || line.length === 0)
                    continue;

                const parts = line.split(":");
                if (parts.length >= 1) {
                    const ssid = parts[0].trim();
                    if (ssid && ssid.length > 0 && !seenSSIDs.has(ssid)) {
                        seenSSIDs.add(ssid);
                        const signalStr = parts.length >= 2 ? parts[1].trim() : "";
                        const signal = signalStr ? parseInt(signalStr, 10) : 0;
                        const security = parts.length >= 3 ? parts[2].trim() : "";
                        ssids.push({
                            ssid: ssid,
                            signal: signalStr,
                            signalValue: isNaN(signal) ? 0 : signal,
                            security: security
                        });
                    }
                }
            }

            ssids.sort((a, b) => {
                return b.signalValue - a.signalValue;
            });

            if (callback)
                callback(ssids);
        });
    }

    function cidrToSubnetMask(cidr: string): string {
        const cidrNum = parseInt(cidr, 10);
        if (isNaN(cidrNum) || cidrNum < 0 || cidrNum > 32) {
            return "";
        }

        const mask = (0xffffffff << (32 - cidrNum)) >>> 0;
        const octet1 = (mask >>> 24) & 0xff;
        const octet2 = (mask >>> 16) & 0xff;
        const octet3 = (mask >>> 8) & 0xff;
        const octet4 = mask & 0xff;

        return `${octet1}.${octet2}.${octet3}.${octet4}`;
    }

    function getWirelessDeviceDetails(interfaceName: string, callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.wirelessDeviceDetails);
            return;
        }
        if (!interfaceName || interfaceName.length === 0) {
            const activeInterface = root.wirelessInterfaces.find(iface => {
                return isConnectedState(iface.state);
            });
            if (activeInterface && activeInterface.device) {
                interfaceName = activeInterface.device;
            } else {
                if (callback)
                    callback(null);
                return;
            }
        }

        executeCommand(["device", "show", interfaceName], result => {
            if (!result.success || !result.output) {
                root.wirelessDeviceDetails = null;
                if (callback)
                    callback(null);
                return;
            }

            const details = parseDeviceDetails(result.output, false);
            root.wirelessDeviceDetails = details;
            if (callback)
                callback(details);
        });
    }

    // Reads the IPv4 configuration (method, address, gateway, DNS, autoconnect)
    // of a connection profile for the ethernet detail page.
    function getIpv4Config(connectionName: string, callback: var): void {
        if (!connectionName || connectionName.length === 0) {
            if (callback)
                callback(null);
            return;
        }

        executeCommand(["-t", "-f", "ipv4.method,ipv4.addresses,ipv4.gateway,ipv4.dns,ipv4.ignore-auto-dns,connection.autoconnect", root.nmcliCommandConnection, "show", connectionName], result => {
            if (!result.success) {
                if (callback)
                    callback(null);
                return;
            }

            const cfg = {
                method: "auto",
                address: "",
                gateway: "",
                dns: "",
                ignoreAutoDns: false,
                autoconnect: true
            };

            const lines = result.output.trim().split("\n");
            for (const line of lines) {
                const idx = line.indexOf(":");
                if (idx < 0)
                    continue;
                const key = line.slice(0, idx).trim();
                const value = line.slice(idx + 1).trim();

                if (key === "ipv4.ignore-auto-dns")
                    cfg.ignoreAutoDns = value === "yes";
                else if (key === "connection.autoconnect")
                    cfg.autoconnect = value !== "no";

                if (value === "" || value === "--")
                    continue;

                if (key === "ipv4.method")
                    cfg.method = value;
                else if (key === "ipv4.addresses")
                    cfg.address = value.split(",")[0].trim();
                else if (key === "ipv4.gateway")
                    cfg.gateway = value;
                else if (key === "ipv4.dns")
                    cfg.dns = value.replace(/;\s*$/, "").split(/[;,]/).map(d => d.trim()).filter(d => d.length > 0).join(", ");
            }

            // Distinguish "automatic + custom DNS only" from plain DHCP.
            if (cfg.method === "auto" && cfg.ignoreAutoDns)
                cfg.method = "auto-dns";

            if (callback)
                callback(cfg);
        });
    }

    // Writes an IPv4 configuration to a connection profile and reactivates it so
    // the change takes effect immediately.
    function setIpv4Config(connectionName: string, config: var, callback: var): void {
        if (!connectionName || connectionName.length === 0) {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "No connection specified",
                    exitCode: -1
                });
            return;
        }

        const dnsList = (config.dns ?? "").split(",").map(d => d.trim()).filter(d => d.length > 0).join(" ");
        if ((config.method === "auto-dns" || config.method === "manual") && dnsList.length === 0 && !config.restoring) {
            if (callback)
                callback({
                    success: false,
                    output: "",
                    error: "At least one DNS server is required",
                    exitCode: -1
                });
            return;
        }
        let cmd = [root.nmcliCommandConnection, "modify", connectionName];

        if (config.method === "manual") {
            cmd.push("ipv4.method", "manual");
            cmd.push("ipv4.addresses", config.address ?? "");
            cmd.push("ipv4.gateway", config.gateway ?? "");
            cmd.push("ipv4.dns", dnsList);
            cmd.push("ipv4.ignore-auto-dns", "yes");
        } else if (config.method === "auto-dns") {
            // DHCP addressing, custom DNS only.
            cmd.push("ipv4.method", "auto");
            cmd.push("ipv4.addresses", "");
            cmd.push("ipv4.gateway", "");
            cmd.push("ipv4.dns", dnsList);
            cmd.push("ipv4.ignore-auto-dns", "yes");
        } else {
            // Full DHCP: clear manual fields and re-enable auto DNS.
            cmd.push("ipv4.method", "auto");
            cmd.push("ipv4.addresses", "");
            cmd.push("ipv4.gateway", "");
            cmd.push("ipv4.dns", "");
            cmd.push("ipv4.ignore-auto-dns", "no");
        }

        // What it had: put back when the new one doesn't connect, else it would fail at every start
        getIpv4Config(connectionName, before => executeCommand(cmd, result => {
            if (!result.success) {
                if (callback)
                    callback(result);
                return;
            }
            // Saved. In use now: taken up again so it counts at once. Another network's isn't joined for it
            executeCommand(["-t", "-f", "UUID,NAME", root.nmcliCommandConnection, "show", "--active"], active => {
                const used = active.output.split("\n").some(l => l.startsWith(`${connectionName}:`) || l.slice(l.indexOf(":") + 1).replace(/\\(.)/g, "$1") === connectionName);
                if (!used) {
                    callback?.(result);
                    return;
                }
                executeCommand([root.nmcliCommandConnection, "up", connectionName], upResult => {
                    Qt.callLater(() => refreshOnConnectionChange());
                    if (!upResult.success && before && !config.restoring) {
                        Toaster.toast(Tr.tr("No connection with these settings"), Tr.tr("The ones from before are back. %1").arg(upResult.error.trim()), "signal_disconnected", Toast.Warning);
                        setIpv4Config(connectionName, Object.assign({
                            restoring: true
                        }, before), () => callback?.(upResult));
                        return;
                    }
                    callback?.(upResult.success ? result : upResult);
                });
            });
        }));
    }

    // Reads cumulative since-boot byte counters from sysfs for an interface and
    // returns a human-readable total via the callback.
    // Reads the negotiated link speed (Mbit/s) from sysfs and stores a
    // human-readable form in ethernetSpeed. nmcli `device show` doesn't expose
    // link speed, so sysfs is the root-free source.
    function getEthernetSpeed(interfaceName: string): void {
        if (!interfaceName || interfaceName.length === 0) {
            root.ethernetSpeed = "";
            return;
        }
        if (sendNetd({ cmd: "ethernetStats", iface: interfaceName }, msg => {
            root.ethernetSpeed = formatEthernetSpeed(msg.speedMbps);
        }))
            return;
        speedProc.command = ["sh", "-c", `cat /sys/class/net/${interfaceName}/speed 2>/dev/null`];
        speedProc.running = true;
    }

    function getEthernetDataUsage(interfaceName: string, callback: var): void {
        if (!interfaceName || interfaceName.length === 0) {
            if (callback)
                callback("");
            return;
        }
        if (sendNetd({ cmd: "ethernetStats", iface: interfaceName }, msg => {
            const human = typeof msg.bytes === "number" ? Units.formatBytes(msg.bytes) : "";
            root.ethernetDataUsage = human;
            if (callback)
                callback(human);
        }))
            return;
        dataUsageProc.iface = interfaceName;
        dataUsageProc.cb = callback;
        dataUsageProc.command = ["sh", "-c", `cat /sys/class/net/${interfaceName}/statistics/rx_bytes /sys/class/net/${interfaceName}/statistics/tx_bytes 2>/dev/null`];
        dataUsageProc.running = true;
    }

    function getEthernetDeviceDetails(interfaceName: string, callback: var): void {
        if (root.netdReady) {
            if (callback)
                callback(root.ethernetDeviceDetails);
            return;
        }
        if (!interfaceName || interfaceName.length === 0) {
            const activeInterface = root.ethernetInterfaces.find(iface => {
                return isConnectedState(iface.state);
            });
            if (activeInterface && activeInterface.device) {
                interfaceName = activeInterface.device;
            } else {
                if (callback)
                    callback(null);
                return;
            }
        }

        executeCommand(["device", "show", interfaceName], result => {
            if (!result.success || !result.output) {
                // Transient failure (e.g. nmcli busy during a toggle). Keep the
                // previous details so dependent UI (gateway, IP/DNS) doesn't
                // blink out and back.
                if (callback)
                    callback(root.ethernetDeviceDetails);
                return;
            }

            const details = parseDeviceDetails(result.output, true);
            root.ethernetDeviceDetails = details;
            if (callback)
                callback(details);
        });
    }

    function parseDeviceDetails(output: string, isEthernet: bool): var {
        const details = {
            ipAddress: "",
            gateway: "",
            dns: [],
            subnet: "",
            macAddress: "",
            speed: ""
        };

        if (!output || output.length === 0) {
            return details;
        }

        const lines = output.trim().split("\n");

        for (let i = 0; i < lines.length; i++) {
            const line = lines[i];
            const parts = line.split(":");
            if (parts.length >= 2) {
                const key = parts[0].trim();
                const value = parts.slice(1).join(":").trim();

                if (key.startsWith("IP4.ADDRESS")) {
                    const ipParts = value.split("/");
                    details.ipAddress = ipParts[0] || "";
                    if (ipParts[1]) {
                        details.subnet = cidrToSubnetMask(ipParts[1]);
                    } else {
                        details.subnet = "";
                    }
                } else if (key === "IP4.GATEWAY") {
                    if (value !== "--") {
                        details.gateway = value;
                    }
                } else if (key.startsWith("IP4.DNS")) {
                    if (value !== "--" && value.length > 0) {
                        details.dns.push(value);
                    }
                } else if (key === "GENERAL.HWADDR") {
                    details.macAddress = value;
                }
            }
        }

        return details;
    }

    function refreshOnConnectionChange(): void {
        if (sendNetd({ cmd: "refresh" }, null))
            return;
        getNetworks(networks => {
            const newActive = root.active;

            if (newActive && newActive.active) {
                delayCall(500, () => {
                    if (root.wirelessInterfaces.length > 0) {
                        const activeWireless = root.wirelessInterfaces.find(iface => {
                            return isConnectedState(iface.state);
                        });
                        if (activeWireless && activeWireless.device) {
                            getWirelessDeviceDetails(activeWireless.device, () => {});
                        }
                    }

                    if (root.ethernetInterfaces.length > 0) {
                        const activeEthernet = root.ethernetInterfaces.find(iface => {
                            return isConnectedState(iface.state);
                        });
                        if (activeEthernet && activeEthernet.device) {
                            getEthernetDeviceDetails(activeEthernet.device, () => {});
                        }
                    }
                });
            } else {
                root.wirelessDeviceDetails = null;
                root.ethernetDeviceDetails = null;
            }

            getWirelessInterfaces(() => {});
            getEthernetInterfaces(() => {
                if (root.activeEthernet && root.activeEthernet.connected) {
                    delayCall(500, () => {
                        getEthernetDeviceDetails(root.activeEthernet.iface, () => {});
                    });
                }
            });
        });
    }

    Component.onCompleted: {
        // caelestia-netd pushes the initial snapshot as soon as it starts.
        if (root.testSession || netdProc.running)
            return;
        getWifiStatus(() => {});
        getNetworks(() => {});
        loadSavedConnections(() => {});
        getWirelessInterfaces(() => {});
        getEthernetInterfaces(() => {});

        delayCall(2000, () => {
            if (root.wirelessInterfaces.length > 0) {
                const activeWireless = root.wirelessInterfaces.find(iface => {
                    return isConnectedState(iface.state);
                });
                if (activeWireless && activeWireless.device) {
                    getWirelessDeviceDetails(activeWireless.device, () => {});
                }
            }

            if (root.ethernetInterfaces.length > 0) {
                const activeEthernet = root.ethernetInterfaces.find(iface => {
                    return isConnectedState(iface.state);
                });
                if (activeEthernet && activeEthernet.device) {
                    getEthernetDeviceDetails(activeEthernet.device, () => {});
                }
            }
        });
    }

    Component {
        id: delayTimerComp

        Timer {
            property var cb: null

            repeat: false
            onTriggered: {
                const f = cb;
                cb = null;
                destroy();
                if (typeof f === "function")
                    f();
            }
        }
    }

    Component {
        id: commandProc

        CommandProcess {}
    }

    Component {
        id: apComp

        AccessPoint {}
    }

    Component {
        id: ethComp

        EthernetDevice {}
    }

    Component {
        id: physicalCheckProc

        Process {
            id: proc

            property var callback: null

            stdout: StdioCollector {
                id: stdoutCollector
            }

            stderr: StdioCollector {
                id: stderrCollector
            }

            onExited: code => {
                Qt.callLater(() => {
                    const callback = proc.callback;
                    const result = {
                        success: code === 0,
                        output: stdoutCollector.text ?? "",
                        error: stderrCollector.text ?? "",
                        exitCode: code
                    };

                    proc.destroy();
                    callback?.(result);
                });
            }
        }
    }

    Process {
        id: dataUsageProc

        property string iface
        property var cb

        stdout: StdioCollector {
            onStreamFinished: {
                const nums = text.trim().split("\n").map(n => parseInt(n.trim(), 10)).filter(n => !isNaN(n));
                if (nums.length < 2) {
                    if (dataUsageProc.cb)
                        dataUsageProc.cb("");
                    return;
                }
                const human = Units.formatBytes(nums[0] + nums[1]);
                root.ethernetDataUsage = human;
                if (dataUsageProc.cb)
                    dataUsageProc.cb(human);
            }
        }
    }

    Process {
        id: speedProc

        stdout: StdioCollector {
            onStreamFinished: {
                const mbit = parseInt(text.trim(), 10);
                // Disconnected/virtual interfaces report -1 or nothing.
                root.ethernetSpeed = root.formatEthernetSpeed(mbit);
            }
        }
    }

    Process {
        id: rescanProc

        command: ["nmcli", "dev", root.nmcliCommandWifi, "list", "--rescan", "yes"]
        onExited: root.getNetworks()
    }

    Process {
        id: netdProc

        running: !root.testSession
        stdinEnabled: true
        command: [`${Paths.libdir}/caelestia-netd`]
        stdout: SplitParser {
            splitMarker: "\n"
            onRead: line => {
                let msg;
                try {
                    msg = JSON.parse(line);
                } catch (e) {
                    return;
                }
                if (msg.kind === "snapshot") {
                    root.netdReady = true;
                    root.applySnapshot(msg.data);
                    root.networkChanged();
                } else if (msg.kind === "ready") {
                    root.netdReady = true;
                } else if (msg.kind === "scanning") {
                    root._scanningState = !!msg.active;
                } else if (msg.kind === "reply" && msg.id !== undefined) {
                    const cb = root._netdPending[msg.id];
                    if (cb) {
                        const next = Object.assign({}, root._netdPending);
                        delete next[msg.id];
                        root._netdPending = next;
                        cb(msg);
                    }
                }
            }
        }
        onExited: {
            root.netdReady = false;
            root._scanningState = false;
            const pending = root._netdPending;
            root._netdPending = ({});
            for (const k in pending) {
                const cb = pending[k];
                if (cb)
                    cb({ ok: false, error: "netd exited" });
            }
            if (!root.testSession)
                netdRestartTimer.start();
        }
    }

    Timer {
        id: netdRestartTimer

        interval: 5000
        onTriggered: {
            if (!root.testSession)
                netdProc.running = true;
        }
    }

    LoggingCategory {
        id: lc

        name: "caelestia.qml.services.nmcli"
        defaultLogLevel: LoggingCategory.Info
    }

    component CommandProcess: Process {
        id: proc

        property var callback: null
        property list<string> cmdArgs: []
        signal processFinished

        environment: ({
                LANG: "C.UTF-8",
                LC_ALL: "C.UTF-8"
            })

        stdout: StdioCollector {
            id: stdoutCollector
        }

        stderr: StdioCollector {
            id: stderrCollector
        }

        onExited: code => Qt.callLater(() => {
                const error = stderrCollector.text ?? "";
                const callback = proc.callback;
                const result = {
                    success: code === 0,
                    output: stdoutCollector.text ?? "",
                    error,
                    exitCode: code,
                    needsPassword: code !== 0 && root.isConnectionCommand(proc.cmdArgs) && root.detectPasswordRequired(error)
                };
                proc.processFinished();
                proc.destroy();
                callback?.(result);
            })
    }

    component AccessPoint: QtObject {
        required property var lastIpcObject
        readonly property string ssid: lastIpcObject.ssid
        readonly property string bssid: lastIpcObject.bssid
        readonly property int strength: lastIpcObject.strength
        readonly property int frequency: lastIpcObject.frequency
        readonly property bool active: lastIpcObject.active
        readonly property string security: lastIpcObject.security
        readonly property bool isSecure: security.length > 0
    }

    component EthernetDevice: QtObject {
        required property var lastIpcObject
        readonly property string iface: lastIpcObject.interface
        readonly property string type: lastIpcObject.type
        readonly property string state: lastIpcObject.state
        readonly property string connection: lastIpcObject.connection
        readonly property bool connected: lastIpcObject.connected
        readonly property string ipAddress: lastIpcObject.ipAddress ?? ""
        readonly property string gateway: lastIpcObject.gateway ?? ""
        readonly property var dns: lastIpcObject.dns ?? []
        readonly property string subnet: lastIpcObject.subnet ?? ""
        readonly property string macAddress: lastIpcObject.macAddress ?? ""
        readonly property string speed: lastIpcObject.speed ?? ""
    }
}
