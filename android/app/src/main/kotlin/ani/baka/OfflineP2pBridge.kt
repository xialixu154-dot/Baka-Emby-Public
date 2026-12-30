package ani.baka

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.wifi.WifiManager
import android.net.wifi.WpsInfo
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pGroup
import android.net.wifi.p2p.WifiP2pManager
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceInfo
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import java.io.File
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.Locale

/**
 * Explicit in-app Wi-Fi Direct session. We never bind the process/default
 * network, enable Wi-Fi behind the user's back or stop arbitrary existing
 * P2P groups. All emitted data stays in the live session (no logs/storage).
 */
@SuppressLint("MissingPermission")
internal class OfflineP2pBridge(
    private val activity: Activity,
    messenger: BinaryMessenger
) : EventChannel.StreamHandler {
    companion object {
        private const val WIFI_PERMISSION_REQUEST = 0x4251
        private const val NOTIFICATION_PERMISSION_REQUEST = 0x4252
        private const val CONTROL = "baka/offline_p2p"
        private const val EVENTS = "baka/offline_p2p_events"
        private val NONCE = Regex("^[a-f0-9]{32}$")
        private const val SHARE_SERVICE = "_baka._tcp"
        private val ADDRESS = Regex("^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$")
    }

    private val app = activity.applicationContext
    private val manager = app.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
    private val wifi = app.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val location = app.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
    private val control = MethodChannel(messenger, CONTROL)
    private val events = EventChannel(messenger, EVENTS)
    private val handler = Handler(Looper.getMainLooper())
    private var channel: WifiP2pManager.Channel? = null
    private var sink: EventChannel.EventSink? = null
    private var permissionResult: MethodChannel.Result? = null
    private var permissionRequest = 0
    private var registered = false
    private var disposed = false

    private var revision = 0L
    private var receiveStopRevision = 0L
    private var guestProviding = false
    private var lastEmitted: Map<String, Any?>? = null
    private var epoch = 0L
    private var query = 0L
    private var readingEpoch: Long? = null
    private var cleanupOwnsGroup = false
    private var phase = "idle"
    private var role = "none"
    private var error: String? = null
    private var selected: String? = null
    private var sessionRequested = false
    private var groupAccepted = false
    private var discoveryRequested = false
    private var discoveryActive = false
    private var groupFormed = false
    private var groupOwner = false
    private var ownerAddress: String? = null
    private var ownerName: String? = null
    private var ownerDevice: String? = null
    private var groupInterface: String? = null
    private var localAddress: String? = null
    private var peers = emptyList<Map<String, Any?>>()
    private var connectedPeers = emptyList<Map<String, Any?>>()
    // DNS-SD is an ephemeral routing hint, never authentication.
    private val pairingPeers = linkedMapOf<String, Map<String, Any?>>()
    private var advertisedPairing = false
    private var pairingRequest = false

    private fun supported() = manager != null &&
        activity.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)
    private fun wifiOn(): Boolean = try { wifi?.isWifiEnabled == true } catch (_: Exception) { false }
    private fun hasPermission(name: String) =
        activity.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED

    private fun wifiPermission(): Boolean =
        if (Build.VERSION.SDK_INT >= 33) hasPermission(Manifest.permission.NEARBY_WIFI_DEVICES)
        else hasPermission(Manifest.permission.ACCESS_FINE_LOCATION)

    private fun notificationPermission() =
        Build.VERSION.SDK_INT < 33 || hasPermission(Manifest.permission.POST_NOTIFICATIONS)

    @Suppress("DEPRECATION")
    private fun locationOn(): Boolean = try {
        if (Build.VERSION.SDK_INT >= 28) location?.isLocationEnabled == true
        else location?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true ||
             location?.isProviderEnabled(LocationManager.NETWORK_PROVIDER) == true
    } catch (_: Exception) { false }

    private fun snapshot(): Map<String, Any?> = mapOf(
        "revision" to revision,
        "phase" to phase, "role" to role,
        "supported" to supported(), "wifiEnabled" to wifiOn(),
        "permissionGranted" to wifiPermission(), "locationEnabled" to locationOn(),
        "notificationPermissionGranted" to notificationPermission(),
        "foregroundActive" to OfflineShareForegroundService.running,
        "receiveStopRevision" to receiveStopRevision,
        "discoveryActive" to discoveryActive,
        "groupFormed" to groupFormed, "isGroupOwner" to groupOwner,
        "groupOwnerAddress" to ownerAddress, "groupOwnerName" to ownerName,
        "groupOwnerDeviceAddress" to ownerDevice,
        "groupInterface" to groupInterface, "localAddress" to localAddress,
        "peers" to peers, "connectedPeers" to connectedPeers,
        "pairingPeerAddress" to pairingPeers.keys.singleOrNull(),
        "clientCount" to if (groupOwner) connectedPeers.size else 0,
        "errorCode" to error
    )

    private fun emit(force: Boolean = false) {
        if (disposed) return
        val value = snapshot()
        val content = value - "revision"
        if (!force && content == lastEmitted) return
        lastEmitted = content
        revision++
        sink?.success(value + ("revision" to revision))
    }

    private fun reply(result: MethodChannel.Result) = result.success(snapshot())
    private fun report(code: String, terminal: Boolean = false) {
        error = code
        if (terminal) phase = "error"
        emit()
    }

    private val protocolEvents = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (disposed) return
            when (intent.action) {
                WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION -> readPeers()
                WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION -> readConnection()
                WifiP2pManager.WIFI_P2P_THIS_DEVICE_CHANGED_ACTION -> readConnection()
                WifiP2pManager.WIFI_P2P_DISCOVERY_CHANGED_ACTION -> {
                    discoveryActive = intent.getIntExtra(
                        WifiP2pManager.EXTRA_DISCOVERY_STATE, -1
                    ) == WifiP2pManager.WIFI_P2P_DISCOVERY_STARTED
                    if (role == "guest" && phase == "discovering") readPeers()
                    emit()
                }
                WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION,
                WifiManager.WIFI_STATE_CHANGED_ACTION,
                LocationManager.MODE_CHANGED_ACTION -> checkAvailability()
            }
        }
    }

    private val localEvents = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (disposed) return
            when (intent.action) {
                OfflineShareForegroundService.USER_STOPPED -> {
                    if (role == "host" || guestProviding) beginCleanup("userStopped")
                    else if (role == "guest") {
                        receiveStopRevision++
                        emit()
                    }
                }
                OfflineShareForegroundService.TASK_REMOVED ->
                    if (role == "host" || role == "guest") beginCleanup("userStopped")
                OfflineShareForegroundService.STATE_CHANGED -> emit()
            }
        }
    }

    init {
        control.setMethodCallHandler(::handle)
        events.setStreamHandler(this)
    }

    @Suppress("DEPRECATION")
    private fun listenReceivers() {
        if (registered || disposed) return
        val protocolFilter = IntentFilter().apply {
            addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_THIS_DEVICE_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_DISCOVERY_CHANGED_ACTION)
            addAction(WifiManager.WIFI_STATE_CHANGED_ACTION)
            addAction(LocationManager.MODE_CHANGED_ACTION)
        }
        val localFilter = IntentFilter().apply {
            addAction(OfflineShareForegroundService.USER_STOPPED)
            addAction(OfflineShareForegroundService.TASK_REMOVED)
            addAction(OfflineShareForegroundService.STATE_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            // Wi-Fi system broadcasts may come from the privileged Wi-Fi
            // process. Do not trust their connection extras: query P2pManager.
            app.registerReceiver(protocolEvents, protocolFilter, Context.RECEIVER_EXPORTED)
            try {
                app.registerReceiver(localEvents, localFilter, Context.RECEIVER_NOT_EXPORTED)
            } catch (e: Exception) {
                app.unregisterReceiver(protocolEvents)
                throw e
            }
        } else {
            app.registerReceiver(protocolEvents, protocolFilter)
            try {
                // The stop/state actions are sent only by our own private
                // service. Signature permission blocks external senders.
                app.registerReceiver(localEvents, localFilter, app.packageName + ".OFFLINE_SHARE_INTERNAL", null)
            } catch (e: Exception) {
                app.unregisterReceiver(protocolEvents)
                throw e
            }
        }
        registered = true
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
        try { listenReceivers() } catch (_: Exception) { error = "receiverUnavailable" }
        emit(force = true)
    }
    override fun onCancel(arguments: Any?) { sink = null }

    private fun ensureChannel(): WifiP2pManager.Channel? {
        if (disposed || !supported()) return null
        channel?.let { return it }
        return try {
            manager?.initialize(app, Looper.getMainLooper()) {
                channel = null
                clearPairingServices(null)
                if (role != "none" || phase == "disconnecting") {
                    ++epoch
                    clearGroup()
                    role = "none"
                    sessionRequested = false
                    groupAccepted = false
                    cleanupOwnsGroup = false
                    readingEpoch = null
                    discoveryRequested = false
                    discoveryActive = false
                    peers = emptyList()
                    stopForeground()
                    report("channelLost", terminal = true)
                }
            }?.also { channel = it }
        } catch (_: Exception) { null }
    }

    private fun precheck(requiresLocation: Boolean): String? = when {
        !supported() -> "unsupported"
        !wifiOn() -> "wifiDisabled"
        !wifiPermission() -> "permissionDenied"
        requiresLocation && !locationOn() -> "locationDisabled"
        else -> null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) {
            result.error("disposed", null, null)
            return
        }
        // The established control channel is also a recovery route if the
        // dedicated channel was not registered on a reused Flutter engine.
        if (call.method == "generateTlsIdentity" || call.method == "generateTlsIdentityRsa") {
            SharedMediaIdentityBridge.generate(call.method == "generateTlsIdentityRsa", result)
            return
        }
        try {
            listenReceivers()
            when (call.method) {
                "refresh" -> {
                    checkAvailability()
                    if (role != "none") {
                        readConnection()
                        readPeers()
                    }
                    emit()
                    reply(result)
                }
                "requestPermissions" -> requestPermission(false, result)
                "requestNotificationPermission" -> requestPermission(true, result)
                "createGroup" -> createGroup(result)
                "discoverPeers" -> discover(call.argument<String>("pairingNonce"), result)
                "advertisePairing" -> advertisePairing(call.argument<String>("pairingNonce"), result)
                "beginReceive" -> {
                    if (role == "guest" && !guestProviding && groupFormed && !groupOwner && phase == "connected" && wifiPermission()) startForeground(receiving = true)
                    reply(result)
                }
                "endReceive" -> {
                    if (role == "guest" && !guestProviding) stopForeground()
                    reply(result)
                }
                // A Wi-Fi Direct client may be the media provider. Group
                // ownership does not determine which phone serves the file.
                "beginProvide" -> {
                    if (role == "guest" && groupFormed && !groupOwner &&
                        phase == "connected" && localAddress != null && wifiPermission()) {
                        guestProviding = true
                        startForeground(receiving = false)
                    }
                    reply(result)
                }
                "endProvide" -> {
                    if (role == "guest" && guestProviding) stopForeground()
                    reply(result)
                }
                "availableBytes" -> {
                    val supplied = call.argument<String>("path")
                    val free = try {
                        val base = File(app.applicationInfo.dataDir).canonicalFile
                        val dir = supplied?.let { File(it).canonicalFile }
                        if (dir == null || !dir.isDirectory ||
                            !dir.path.startsWith(base.path + File.separator)) -1L
                        else StatFs(dir.path).availableBytes
                    } catch (_: Exception) { -1L }
                    result.success(free)
                }
                "connect" -> connect(call.argument<String>("deviceAddress"), result)
                "disconnect" -> {
                    beginCleanup(null)
                    reply(result)
                }
                else -> result.notImplemented()
            }
        } catch (_: SecurityException) {
            if (role != "none") beginCleanup("permissionDenied") else report("permissionDenied", true)
            reply(result)
        } catch (_: Exception) {
            report("systemError", role == "none")
            reply(result)
        }
    }

    private fun requestPermission(notification: Boolean, result: MethodChannel.Result) {
        if (!notification && !supported()) {
            report("unsupported", true)
            reply(result)
            return
        }
        if ((notification && notificationPermission()) || (!notification && wifiPermission())) {
            if (error == "permissionDenied") { error = null; if (role == "none") phase = "idle" }
            emit(); reply(result); return
        }
        if (permissionResult != null) {
            result.error("permissionRequestInProgress", null, null)
            return
        }
        val permissions = if (notification) {
            arrayOf(Manifest.permission.POST_NOTIFICATIONS)
        } else if (Build.VERSION.SDK_INT >= 33) {
            arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
        } else {
            // Android 12 asks coarse+fine together for precise location.
            arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION, Manifest.permission.ACCESS_FINE_LOCATION)
        }
        permissionRequest = if (notification) NOTIFICATION_PERMISSION_REQUEST else WIFI_PERMISSION_REQUEST
        permissionResult = result
        try { activity.requestPermissions(permissions, permissionRequest) }
        catch (_: Exception) {
            permissionResult = null
            permissionRequest = 0
            report(if (notification) "notificationDenied" else "permissionDenied", role == "none")
            reply(result)
        }
    }

    fun onRequestPermissionsResult(requestCode: Int): Boolean {
        if (requestCode != permissionRequest || permissionResult == null) return false
        val result = permissionResult!!
        permissionResult = null
        permissionRequest = 0
        val granted = if (requestCode == NOTIFICATION_PERMISSION_REQUEST) notificationPermission() else wifiPermission()
        if (!granted) {
            if (requestCode == WIFI_PERMISSION_REQUEST && role != "none") beginCleanup("permissionDenied")
            else report(if (requestCode == NOTIFICATION_PERMISSION_REQUEST) "notificationDenied" else "permissionDenied", role == "none")
        } else {
            error = null
            if (role == "none" && phase == "error") phase = "idle"
            emit()
        }
        reply(result)
        return true
    }

    private fun idleAvailable(result: MethodChannel.Result, locationNeeded: Boolean): WifiP2pManager.Channel? {
        precheck(locationNeeded)?.let { report(it, role == "none"); reply(result); return null }
        if (cleanupOwnsGroup) {
            report("cleanupRequired"); reply(result); return null
        }
        if (role != "none" || phase == "disconnecting") {
            report("sessionBusy"); reply(result); return null
        }
        return ensureChannel() ?: run { report("channelUnavailable", true); reply(result); null }
    }

    private fun action(token: Long, success: () -> Unit, fail: (String) -> Unit) =
        object : WifiP2pManager.ActionListener {
            override fun onSuccess() { if (!disposed && token == epoch) success() }
            override fun onFailure(reason: Int) {
                if (!disposed && token == epoch) fail(when (reason) {
                    WifiP2pManager.P2P_UNSUPPORTED -> "unsupported"
                    WifiP2pManager.BUSY -> "busy"
                    else -> "systemError"
                })
            }
        }

    // Refuse to adopt/tear down a Wi-Fi Direct group created outside this
    // sharing session. Action success means accepted, not connected.
    private fun requireEmptyGroup(token: Long, c: WifiP2pManager.Channel, run: () -> Unit) {
        try { manager!!.requestGroupInfo(c) { group ->
            if (disposed || token != epoch) return@requestGroupInfo
            if (group != null) {
                sessionRequested = false
                groupAccepted = false
                beginCleanup("groupAlreadyExists")
                return@requestGroupInfo
            }
            try { run() }
            catch (_: SecurityException) { beginCleanup("permissionDenied") }
            catch (_: Exception) { beginCleanup("systemError") }
        } } catch (_: SecurityException) { beginCleanup("permissionDenied") } catch (_: Exception) { beginCleanup("systemError") }
    }

    private fun createGroup(result: MethodChannel.Result) {
        val locationNeeded = OfflineP2pCompatibility.hostNeedsLocation(
            Build.MANUFACTURER, Build.BRAND, Build.VERSION.SDK_INT)
        val c = idleAvailable(result, locationNeeded) ?: return
        val token = ++epoch
        role = "host"; phase = "creating"; error = null
        emit()
        reply(result)
        schedulePoll(token)
        scheduleConnectionTimeout(token)
        requireEmptyGroup(token, c) {
            startForeground()
            sessionRequested = true
            manager!!.createGroup(c, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    if (disposed || token != epoch) {
                        // Native formation can finish just after a cancel.
                        if (!disposed && role == "none") cleanupLateAccepted(c)
                        return
                    }
                    groupAccepted = true
                    readConnection()
                }
                override fun onFailure(reason: Int) {
                    if (disposed || token != epoch) return
                    sessionRequested = false
                    beginCleanup(OfflineP2pCompatibility.createFailure(
                        reason == WifiP2pManager.P2P_UNSUPPORTED,
                        reason == WifiP2pManager.BUSY, locationOn()))
                }
            })
        }
    }

    private fun discover(nonce: String?, result: MethodChannel.Result) {
        val c = if (role == "guest" && phase == "discovering") {
            precheck(true)?.let { report(it); reply(result); return }
            ensureChannel() ?: run { report("channelUnavailable"); reply(result); return }
        } else idleAvailable(result, true) ?: return
        val token = ++epoch
        role = "guest"; phase = "discovering"; error = null
        peers = emptyList(); pairingPeers.clear()
        emit()
        reply(result)
        schedulePoll(token)
        requireEmptyGroup(token, c) {
            discoveryRequested = true
            manager!!.discoverPeers(c, action(token, {
                discoveryActive = true
                emit()
                readPeers()
                if (nonce != null && NONCE.matches(nonce)) discoverPairing(c, token, nonce)
            }, { code ->
                discoveryRequested = false
                beginCleanup(code)
            }))
        }
    }

    private fun advertisePairing(nonce: String?, result: MethodChannel.Result) {
        val c = channel
        if (nonce == null || !NONCE.matches(nonce) || c == null || role != "host" ||
            !groupFormed || !groupOwner || !wifiPermission()) {
            reply(result); return
        }
        val token = epoch
        try {
            if (advertisedPairing) manager?.clearLocalServices(c, null)
            advertisedPairing = true
            manager?.addLocalService(c, WifiP2pDnsSdServiceInfo.newInstance(
                "baka-$nonce", SHARE_SERVICE, emptyMap<String, String>()),
                object : WifiP2pManager.ActionListener {
                    override fun onSuccess() { if (!disposed && token == epoch) emit() }
                    override fun onFailure(reason: Int) {
                        if (!disposed && token == epoch) advertisedPairing = false
                    }
                })
        } catch (_: Exception) { advertisedPairing = false }
        reply(result)
    }

    private fun discoverPairing(c: WifiP2pManager.Channel, token: Long, nonce: String) {
        val m = manager ?: return
        val instance = "baka-$nonce"
        try {
            if (pairingRequest) m.clearServiceRequests(c, null)
            pairingRequest = true
            m.setDnsSdResponseListeners(c, WifiP2pManager.DnsSdServiceResponseListener { name, _, device ->
                if (disposed || token != epoch || role != "guest" || phase != "discovering" ||
                    !name.equals(instance, ignoreCase = true)) return@DnsSdServiceResponseListener
                val address = device.deviceAddress?.lowercase(Locale.ROOT)
                if (address == null || !ADDRESS.matches(address) || address == "02:00:00:00:00:00") return@DnsSdServiceResponseListener
                if (pairingPeers.size < 8 || pairingPeers.containsKey(address)) pairingPeers[address] = peer(device)
                peers = (peers + pairingPeers.values).distinctBy { it["address"] }
                emit()
            }, WifiP2pManager.DnsSdTxtRecordListener { _, _, _ -> })
            m.addServiceRequest(c, WifiP2pDnsSdServiceRequest.newInstance(instance, SHARE_SERVICE),
                object : WifiP2pManager.ActionListener {
                    override fun onSuccess() {
                        if (!disposed && token == epoch && phase == "discovering") {
                            try { m.discoverServices(c, null) } catch (_: Exception) { }
                        }
                    }
                    override fun onFailure(reason: Int) { }
                })
        } catch (_: Exception) { }
    }

    private fun clearPairingServices(c: WifiP2pManager.Channel?) {
        if (c != null) {
            if (pairingRequest) try { manager?.clearServiceRequests(c, null) } catch (_: Exception) { }
            if (advertisedPairing) try { manager?.clearLocalServices(c, null) } catch (_: Exception) { }
        }
        pairingRequest = false; advertisedPairing = false; pairingPeers.clear()
    }

    @Suppress("DEPRECATION")
    private fun connect(address: String?, result: MethodChannel.Result) {
        precheck(true)?.let { report(it); reply(result); return }
        if (role != "guest" || phase != "discovering" || groupFormed) {
            report("selectPeerAfterDiscovery", role == "none"); reply(result); return
        }
        val target = address?.lowercase(Locale.ROOT)
        if (target == null || !ADDRESS.matches(target) || peers.none { it["address"] == target }) {
            report("peerUnavailable"); reply(result); return
        }
        val c = ensureChannel() ?: run { report("channelUnavailable"); reply(result); return }
        val token = ++epoch
        selected = target; phase = "connecting"; error = null
        clearPairingServices(c)
        emit()
        reply(result)
        schedulePoll(token)
        scheduleConnectionTimeout(token)
        requireEmptyGroup(token, c) {
            val config = WifiP2pConfig().apply {
                deviceAddress = target
                groupOwnerIntent = 0
                wps.setup = WpsInfo.PBC
            }
            sessionRequested = true
            manager!!.connect(c, config, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    if (disposed || token != epoch) {
                        if (!disposed && role == "none") cleanupLateAccepted(c)
                        return
                    }
                    groupAccepted = true
                    readConnection()
                }
                override fun onFailure(reason: Int) {
                    if (disposed || token != epoch) return
                    sessionRequested = false
                    beginCleanup(if (reason == WifiP2pManager.BUSY) "busy" else if (reason == WifiP2pManager.P2P_UNSUPPORTED) "unsupported" else "connectFailed")
                }
            })
        }
    }

    private fun peer(device: WifiP2pDevice): Map<String, Any?> =
        mapOf("name" to (device.deviceName?.take(80) ?: ""),
            "address" to (device.deviceAddress?.lowercase(Locale.ROOT) ?: ""), "status" to device.status)

    private fun readPeers() {
        if (disposed || role != "guest" || phase != "discovering" || !wifiPermission() || !locationOn()) return
        val c = channel ?: return
        val token = epoch
        try {
            manager!!.requestPeers(c) { list ->
                if (!disposed && token == epoch && phase == "discovering") {
                    peers = list.deviceList.filter { d -> d.deviceAddress?.let { ADDRESS.matches(it) && it != "02:00:00:00:00:00" } == true }
                        .map(::peer).sortedBy { it["name"] as String }
                    peers = (peers + pairingPeers.values).distinctBy { it["address"] }
                    emit()
                }
            }
        } catch (_: SecurityException) { beginCleanup("permissionDenied") }
        catch (_: Exception) { report("peerReadFailed") }
    }

    private fun readConnection() {
        if (disposed || role == "none" || !sessionRequested || !wifiPermission()) return
        val c = channel ?: return
        val token = epoch
        if (readingEpoch == token) return
        readingEpoch = token
        val request = ++query
        fun releaseRead() { if (token == epoch && request == query) readingEpoch = null }
        handler.postDelayed({ releaseRead() }, 4500)
        try {
            manager!!.requestConnectionInfo(c) { info ->
                if (disposed || token != epoch || request != query) return@requestConnectionInfo
                if (!info.groupFormed || info.groupOwnerAddress == null) {
                    releaseRead()
                    if (phase == "connected") beginCleanup("connectionLost", remove = false)
                    return@requestConnectionInfo
                }
                if (info.isGroupOwner != (role == "host")) {
                    releaseRead()
                    groupAccepted = true
                    beginCleanup("unexpectedRole")
                    return@requestConnectionInfo
                }
                try {
                    manager.requestGroupInfo(c) { group ->
                        if (disposed || token != epoch || request != query) return@requestGroupInfo
                        releaseRead()
                        if (group != null) acceptGroup(group, info.groupOwnerAddress.hostAddress, info.isGroupOwner)
                    }
                } catch (_: SecurityException) { releaseRead(); beginCleanup("permissionDenied") }
                catch (_: Exception) { releaseRead(); report("connectionInfoFailed") }
            }
        } catch (_: SecurityException) { releaseRead(); beginCleanup("permissionDenied") }
        catch (_: Exception) { releaseRead(); report("connectionInfoFailed") }
    }

    private fun acceptGroup(group: WifiP2pGroup, address: String?, isOwner: Boolean) {
        val owner = group.owner
        val ownerMac = owner?.deviceAddress?.lowercase(Locale.ROOT)
        if (!isOwner && ownerMac != null && ADDRESS.matches(ownerMac) &&
            ownerMac != "02:00:00:00:00:00" && selected != ownerMac) {
            groupAccepted = true
            beginCleanup("unexpectedPeer")
            return
        }
        if (address.isNullOrBlank() || address == "0.0.0.0") return
        groupAccepted = true
        groupFormed = true
        groupOwner = isOwner
        ownerAddress = address
        ownerName = owner?.deviceName?.take(80)
        ownerDevice = ownerMac
        groupInterface = group.`interface`
        localAddress = if (isOwner) address else groupInterface?.let(::interfaceAddress)
        connectedPeers = if (isOwner) group.clientList.map(::peer) else if (owner != null) listOf(peer(owner)) else emptyList()
        discoveryActive = false
        phase = "connected"
        error = null
        emit()
    }

    private fun interfaceAddress(name: String): String? = try {
        NetworkInterface.getByName(name)?.inetAddresses?.toList()
            ?.firstOrNull { it is Inet4Address && !it.isLoopbackAddress && !it.isAnyLocalAddress }
            ?.hostAddress
    } catch (_: Exception) { null }

    private fun scheduleConnectionTimeout(token: Long) {
        handler.postDelayed({
            if (!disposed && token == epoch && (phase == "creating" || phase == "connecting"))
                beginCleanup("connectionTimeout")
        }, 45000)
    }

    private fun schedulePoll(token: Long) {
        handler.postDelayed({
            if (disposed || token != epoch || role == "none") return@postDelayed
            checkAvailability()
            if (role == "none" || token != epoch) return@postDelayed
            if (phase == "discovering") readPeers() else readConnection()
            schedulePoll(token)
        }, 2000)
    }

    private fun checkAvailability() {
        if (role != "none") {
            precheck(phase == "discovering")?.let { beginCleanup(it); return }
        }
        if (role == "none" && phase == "idle" && !wifiOn()) error = "wifiDisabled"
        if (role == "none" && phase == "idle" && wifiOn() && error == "wifiDisabled") error = null
        emit()
    }

    private fun startForeground(receiving: Boolean = false) {
        val intent = Intent(app, OfflineShareForegroundService::class.java).setAction(OfflineShareForegroundService.START).putExtra("receiving", receiving)
        OfflineShareForegroundService.allowStart = true
        try {
            if (Build.VERSION.SDK_INT >= 26) app.startForegroundService(intent)
            else app.startService(intent)
        } catch (_: Exception) {
            OfflineShareForegroundService.allowStart = false
            // Screen-on sharing remains available, state advertises no FGS.
        }
    }

    private fun stopForeground() {
        guestProviding = false
        OfflineShareForegroundService.allowStart = false
        try { app.stopService(Intent(app, OfflineShareForegroundService::class.java)) }
        catch (_: Exception) { }
    }

    private fun clearGroup() {
        groupFormed = false; groupOwner = false; ownerAddress = null
        ownerName = null; ownerDevice = null; groupInterface = null
        localAddress = null; connectedPeers = emptyList()
    }

    private fun beginCleanup(code: String?, remove: Boolean = true) {
        if (phase == "disconnecting") return
        val c = channel
        val token = ++epoch
        val shouldRemove = remove && (sessionRequested || groupAccepted || cleanupOwnsGroup)
        cleanupOwnsGroup = shouldRemove
        readingEpoch = null
        val shouldStopDiscovery = discoveryRequested
        role = "none"; phase = "disconnecting"; error = code
        clearGroup(); peers = emptyList(); selected = null
        clearPairingServices(c)
        discoveryActive = false
        sessionRequested = false; groupAccepted = false; discoveryRequested = false
        stopForeground()
        emit() // Flutter stops the TLS server before group teardown completes.
        fun finish(failed: Boolean = false) {
            if (disposed || token != epoch || phase != "disconnecting") return
            cleanupOwnsGroup = failed && shouldRemove
            phase = if (code == null || code == "userStopped") "idle" else "error"
            if (failed) { phase = "error"; error = "cleanupFailed" }
            emit()
        }
        if (c == null || manager == null) { finish(shouldRemove); return }
        if (shouldStopDiscovery) {
            try { manager.stopPeerDiscovery(c, null) } catch (_: Exception) { }
        }
        if (!shouldRemove) { finish(); return }
        fun removeNow() {
            if (disposed || token != epoch) return
            try {
                manager.removeGroup(c, object : WifiP2pManager.ActionListener {
                    override fun onSuccess() = finish()
                    override fun onFailure(reason: Int) {
                        // On cancelled negotiation a missing group is normal.
                        try { manager.requestGroupInfo(c) { group -> finish(group != null) } }
                        catch (_: Exception) { finish(true) }
                    }
                })
            } catch (_: Exception) { finish(true) }
        }
        try {
            manager.cancelConnect(c, object : WifiP2pManager.ActionListener {
                override fun onSuccess() = removeNow()
                override fun onFailure(reason: Int) = removeNow()
            })
        } catch (_: Exception) { removeNow() }
        handler.postDelayed({ finish(true) }, 7000)
    }

    private fun cleanupLateAccepted(c: WifiP2pManager.Channel) {
        // A cancelled accepted native request may finish after disconnect.
        // Never touch a new in-app session started since that cancellation.
        if (role != "none" || disposed) return
        try { manager?.cancelConnect(c, null); manager?.removeGroup(c, null) }
        catch (_: Exception) { }
    }

    fun dispose() {
        if (disposed) return
        val c = channel
        clearPairingServices(c)
        if (discoveryRequested && c != null) try { manager?.stopPeerDiscovery(c, null) } catch (_: Exception) { }
        if (c != null && (sessionRequested || groupAccepted || cleanupOwnsGroup)) {
            try { manager?.cancelConnect(c, null); manager?.removeGroup(c, null) } catch (_: Exception) { }
        }
        stopForeground()
        disposed = true
        ++epoch
        handler.removeCallbacksAndMessages(null)
        permissionResult?.error("disposed", null, null)
        permissionResult = null
        if (registered) {
            try { app.unregisterReceiver(protocolEvents) } catch (_: Exception) { }
            try { app.unregisterReceiver(localEvents) } catch (_: Exception) { }
        }
        registered = false
        control.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
        // Closing a channel immediately can discard the submitted removeGroup.
        if (Build.VERSION.SDK_INT >= 27 && c != null) {
            Handler(Looper.getMainLooper()).postDelayed({ try { c.close() } catch (_: Exception) { } }, 3000)
        }
    }
}
