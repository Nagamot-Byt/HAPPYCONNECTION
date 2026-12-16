package com.medlinkconnect.medlink_connect

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.random.Random

/**
 * Estado compartido entre el servicio VPN y [MainActivity] (mismo proceso).
 */
object SplitTunnelState {
    @Volatile
    var active: Boolean = false

    @Volatile
    var subnets: List<String> = emptyList()

    @Volatile
    var lastError: String? = null
}

/**
 * Túnel dividido sin root.
 *
 * Android no permite a una app normal agregar rutas a `wlan0`, así que la única
 * vía sancionada es capturar las subredes hospitalarias con un [VpnService] y
 * reenviarlas por la red física. Este servicio implementa un relay IPv4 de
 * TCP y UDP en espacio de usuario: cada conexión TCP del cliente RDP se
 * traduce a un socket protegido hacia el destino real, y los datagramas UDP
 * (por ejemplo DNS) se reenvían de forma directa.
 */
class SplitTunnelVpnService : VpnService() {

    companion object {
        const val ACTION_START = "com.medlinkconnect.vpn.START"
        const val ACTION_STOP = "com.medlinkconnect.vpn.STOP"
        const val EXTRA_SUBNETS = "subnets"

        private const val NOTIFICATION_CHANNEL_ID = "medlink_vpn"
        private const val NOTIFICATION_ID = 0x5651

        private const val MTU = 1500
        private const val TUN_ADDRESS = "10.255.255.1"
        private const val TCP_WINDOW = 65535
        private const val TCP_MAX_PAYLOAD = 1360
        private const val UNACKED_LIMIT = 32768
        private const val MAX_RETRIES = 8

        const val IPPROTO_TCP = 6
        const val IPPROTO_UDP = 17

        const val FLAG_FIN = 0x01
        const val FLAG_SYN = 0x02
        const val FLAG_RST = 0x04
        const val FLAG_PSH = 0x08
        const val FLAG_ACK = 0x10

        val EMPTY = ByteArray(0)
    }

    private val tunLock = Any()
    private val writeLock = Any()
    private var tun: ParcelFileDescriptor? = null
    private var tunInput: FileInputStream? = null
    private var tunOutput: FileOutputStream? = null
    private var readerThread: Thread? = null
    private var retransmitThread: Thread? = null

    private val sessions = ConcurrentHashMap<String, TcpSession>()
    private val udpPool = Executors.newCachedThreadPool()
    private var running = false
    private var packetId = 0

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopTunnel()
                stopForegroundSafe()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_START -> {
                // Android exige promover a servicio en primer plano cuando se
                // inició con startForegroundService() y para que el túnel siga
                // activo mientras el cliente RDP externo queda en primer plano.
                promoteToForeground()
                val requested = intent.getStringArrayListExtra(EXTRA_SUBNETS)
                    ?.map { it.trim() }
                    ?.filter { it.isNotEmpty() }
                    ?: emptyList()
                if (requested.isEmpty()) {
                    SplitTunnelState.lastError = "No hay subredes para tunelizar."
                    stopTunnel()
                    stopForegroundSafe()
                    stopSelf()
                    return START_NOT_STICKY
                }
                try {
                    startTunnel(requested)
                } catch (t: Throwable) {
                    SplitTunnelState.lastError =
                        "No se pudo establecer el túnel: ${t.message}"
                    stopTunnel()
                    stopForegroundSafe()
                    stopSelf()
                }
            }
            else -> {
                // Reinicio del sistema sin configuración: no hacer nada.
                stopForegroundSafe()
                stopSelf()
            }
        }
        return START_STICKY
    }

    private fun promoteToForeground() {
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && manager != null) {
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                "Túnel dividido",
                NotificationManager.IMPORTANCE_LOW
            )
            manager.createNotificationChannel(channel)
        }
        val contentIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, NOTIFICATION_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val icon = applicationInfo.icon.takeIf { it != 0 }
            ?: android.R.drawable.stat_sys_warning
        val notification = builder
            .setContentTitle("MedLink Connect")
            .setContentText("Túnel dividido activo")
            .setSmallIcon(icon)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
        startForeground(NOTIFICATION_ID, notification)
    }

    private fun stopForegroundSafe() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    override fun onRevoke() {
        stopTunnel()
        stopForegroundSafe()
        stopSelf()
        super.onRevoke()
    }

    override fun onDestroy() {
        stopTunnel()
        stopForegroundSafe()
        udpPool.shutdownNow()
        super.onDestroy()
    }

    // ============================================================
    // Ciclo de vida del túnel
    // ============================================================
    private fun startTunnel(subnets: List<String>) {
        synchronized(tunLock) {
            stopTunnelLocked()
            SplitTunnelState.lastError = null

            val builder = Builder()
                .setSession("MedLink Connect - túnel dividido")
                .setMtu(MTU)
                .addAddress(TUN_ADDRESS, 32)
                .setBlocking(true)

            var added = 0
            for (raw in subnets) {
                val parsed = parseCidr(raw) ?: continue
                try {
                    builder.addRoute(parsed.first, parsed.second)
                    added++
                } catch (_: IllegalArgumentException) {
                    // Subred inválida: se omite.
                }
            }
            if (added == 0) {
                throw IllegalArgumentException("Ninguna subred válida para el túnel.")
            }
            // La propia app no debe quedar capturada por el túnel.
            try {
                builder.addDisallowedApplication(packageName)
            } catch (_: Throwable) {
            }

            val descriptor = builder.establish()
                ?: throw IllegalStateException(
                    "Android no otorgó el permiso de VPN."
                )

            tun = descriptor
            tunInput = FileInputStream(descriptor.fileDescriptor)
            tunOutput = FileOutputStream(descriptor.fileDescriptor)
            running = true
            SplitTunnelState.active = true
            SplitTunnelState.subnets = normalizedSubnets(subnets)

            readerThread = Thread({ readLoop() }, "medlink-vpn-reader").apply {
                isDaemon = true
                start()
            }
            retransmitThread = Thread({ retransmitLoop() }, "medlink-vpn-retransmit")
                .apply {
                    isDaemon = true
                    start()
                }
        }
    }

    private fun stopTunnel() {
        synchronized(tunLock) { stopTunnelLocked() }
    }

    private fun stopTunnelLocked() {
        running = false
        SplitTunnelState.active = false
        SplitTunnelState.subnets = emptyList()
        for (session in sessions.values) {
            runCatching { session.close() }
        }
        sessions.clear()
        runCatching { readerThread?.interrupt() }
        runCatching { retransmitThread?.interrupt() }
        readerThread = null
        retransmitThread = null
        runCatching { tunInput?.close() }
        runCatching { tunOutput?.close() }
        runCatching { tun?.close() }
        tunInput = null
        tunOutput = null
        tun = null
    }

    private fun normalizedSubnets(subnets: List<String>): List<String> =
        subnets.map { it.trim() }
            .filter { it.isNotEmpty() }
            .distinct()

    // ============================================================
    // Lectura del túnel
    // ============================================================
    private fun readLoop() {
        val buffer = ByteArray(MTU)
        val input = tunInput ?: return
        while (running) {
            val length = try {
                input.read(buffer)
            } catch (_: Throwable) {
                break
            }
            if (length <= 0) continue
            try {
                handleIpPacket(buffer, length)
            } catch (_: Throwable) {
                // Un paquete malformado no debe tumbar el túnel.
            }
        }
    }

    private fun handleIpPacket(packet: ByteArray, length: Int) {
        if (length < 20) return
        val version = (packet[0].toInt() ushr 4) and 0x0F
        if (version != 4) return
        val headerLength = (packet[0].toInt() and 0x0F) * 4
        if (headerLength < 20 || headerLength > length) return
        val protocol = packet[9].toInt() and 0xFF
        val srcIp = packet.copyOfRange(12, 16)
        val dstIp = packet.copyOfRange(16, 20)
        val payloadLength = length - headerLength
        if (payloadLength <= 0) return
        when (protocol) {
            6 -> handleTcp(packet, headerLength, length, srcIp, dstIp)
            17 -> handleUdp(packet, headerLength, length, srcIp, dstIp)
            else -> Unit // ICMP y otros no se reenvían.
        }
    }

    // ============================================================
    // TCP
    // ============================================================
    private fun handleTcp(
        packet: ByteArray,
        offset: Int,
        length: Int,
        srcIp: ByteArray,
        dstIp: ByteArray
    ) {
        if (length < offset + 20) return
        val srcPort = readU16(packet, offset)
        val dstPort = readU16(packet, offset + 2)
        val seq = readU32(packet, offset + 4)
        val ack = readU32(packet, offset + 8)
        val dataOffset = ((packet[offset + 12].toInt() ushr 4) and 0x0F) * 4
        if (dataOffset < 20 || offset + dataOffset > length) return
        val flags = packet[offset + 13].toInt() and 0xFF
        val payloadStart = offset + dataOffset
        val payloadLength = length - payloadStart
        val key = keyOf(srcIp, srcPort, dstIp, dstPort)

        if (flags and FLAG_SYN != 0 && flags and FLAG_ACK == 0) {
            openSession(key, srcIp, srcPort, dstIp, dstPort, seq)
            return
        }

        val session = sessions[key] ?: run {
            if (flags and FLAG_RST == 0) {
                sendTcp(srcIp, srcPort, dstIp, dstPort, seq, 0, FLAG_RST or FLAG_ACK, EMPTY)
            }
            return
        }

        if (flags and FLAG_RST != 0) {
            sessions.remove(key)
            runCatching { session.close() }
            return
        }

        session.onClientPacket(
            flags = flags,
            seq = seq,
            ack = ack,
            payload = if (payloadLength > 0)
                packet.copyOfRange(payloadStart, length) else EMPTY
        )
    }

    private fun openSession(
        key: String,
        clientIp: ByteArray,
        clientPort: Int,
        serverIp: ByteArray,
        serverPort: Int,
        clientSeq: Int
    ) {
        if (sessions.containsKey(key)) return
        val session = TcpSession(key, clientIp, clientPort, serverIp, serverPort, clientSeq)
        sessions[key] = session
        Thread({
            try {
                val socket = session.socket
                if (!protect(socket)) {
                    throw IllegalStateException("No se pudo proteger el socket.")
                }
                socket.tcpNoDelay = true
                socket.connect(
                    InetSocketAddress(
                        InetAddress.getByAddress(serverIp),
                        serverPort
                    ),
                    10000
                )
                session.onConnected()
            } catch (_: Throwable) {
                sessions.remove(key)
                session.reject()
                runCatching { session.close() }
            }
        }, "medlink-vpn-connect").apply {
            isDaemon = true
            start()
        }
    }

    private inner class TcpSession(
        private val key: String,
        private val clientIp: ByteArray,
        private val clientPort: Int,
        private val serverIp: ByteArray,
        private val serverPort: Int,
        clientIsn: Int
    ) {
        private val lock = Object()
        val socket = Socket()

        private var serverIsn = Random.nextInt()
        private var nextClientSeq = clientIsn + 1
        private var nextServerSeq = serverIsn + 1
        private var clientAck = serverIsn + 1
        private var established = false
        private var closed = false
        private var clientFin = false
        private var serverFin = false

        private val unacked = mutableListOf<SentSegment>()

        fun onConnected() {
            synchronized(lock) {
                if (closed) return
                established = true
                send(FLAG_SYN or FLAG_ACK, EMPTY, serverIsn)
            }
            Thread({ serverReadLoop() }, "medlink-vpn-server-read").apply {
                isDaemon = true
                start()
            }
        }

        fun onClientPacket(flags: Int, seq: Int, ack: Int, payload: ByteArray) {
            synchronized(lock) {
                if (closed) return
                if (flags and FLAG_ACK != 0 && established) {
                    clientAck = ack
                    unacked.removeAll { seg ->
                        val end = seg.seq + seg.payload.size
                        ack - end >= 0
                    }
                }
                if (flags and FLAG_SYN != 0 && flags and FLAG_ACK != 0) {
                    return // ACK del handshake
                }
                if (payload.isNotEmpty()) {
                    val diff = seq - nextClientSeq
                    if (diff == 0) {
                        try {
                            socket.getOutputStream().write(payload)
                            socket.getOutputStream().flush()
                        } catch (_: Throwable) {
                            abort()
                            return
                        }
                        nextClientSeq += payload.size
                        send(FLAG_ACK, EMPTY, nextServerSeq)
                    } else if (diff < 0) {
                        send(FLAG_ACK, EMPTY, nextServerSeq)
                    }
                }
                if (flags and FLAG_FIN != 0 && !clientFin) {
                    clientFin = true
                    nextClientSeq += 1
                    runCatching { socket.shutdownOutput() }
                    send(FLAG_ACK, EMPTY, nextServerSeq)
                    if (serverFin) finish()
                }
            }
        }

        private fun serverReadLoop() {
            val buffer = ByteArray(16384)
            while (true) {
                val read = try {
                    socket.getInputStream().read(buffer)
                } catch (_: Throwable) {
                    -1
                }
                if (read < 0) {
                    synchronized(lock) {
                        if (!closed && !serverFin) {
                            serverFin = true
                            send(FLAG_FIN or FLAG_ACK, EMPTY, nextServerSeq)
                            nextServerSeq += 1
                        }
                    }
                    cleanup()
                    return
                }
                if (read == 0) continue
                sendServerPayload(buffer, read)
            }
        }

        private fun sendServerPayload(buffer: ByteArray, length: Int) {
            var offset = 0
            while (offset < length) {
                val chunk = minOf(TCP_MAX_PAYLOAD, length - offset)
                val data = buffer.copyOfRange(offset, offset + chunk)
                synchronized(lock) {
                    if (closed) return
                    var waited = 0
                    while (nextServerSeq - clientAck > UNACKED_LIMIT && waited < 10000) {
                        try {
                            lock.wait(100)
                        } catch (_: InterruptedException) {
                            return
                        }
                        waited += 100
                        if (closed) return
                    }
                    send(FLAG_PSH or FLAG_ACK, data, nextServerSeq)
                    nextServerSeq += data.size
                }
                offset += chunk
            }
        }

        private fun send(flags: Int, payload: ByteArray, seq: Int) {
            sendTcp(clientIp, clientPort, serverIp, serverPort, seq, nextClientSeq, flags, payload)
            if (payload.isNotEmpty() && flags and FLAG_SYN == 0) {
                unacked.add(SentSegment(seq, payload, System.currentTimeMillis(), flags))
                if (unacked.size > 512) unacked.removeAt(0)
            }
        }

        fun retransmit() {
            synchronized(lock) {
                if (closed || !established) return
                val now = System.currentTimeMillis()
                val expired = unacked.filter { now - it.sentAt > 500 }
                for (segment in expired) {
                    if (segment.retries >= MAX_RETRIES) {
                        abort()
                        return
                    }
                    sendTcp(
                        clientIp, clientPort, serverIp, serverPort,
                        segment.seq, nextClientSeq, segment.flags, segment.payload
                    )
                    segment.sentAt = now
                    segment.retries++
                }
            }
        }

        fun reject() {
            synchronized(lock) {
                sendTcp(
                    clientIp, clientPort, serverIp, serverPort,
                    nextServerSeq, nextClientSeq, FLAG_RST or FLAG_ACK, EMPTY
                )
            }
        }

        private fun abort() {
            if (closed) return
            sendTcp(
                clientIp, clientPort, serverIp, serverPort,
                nextServerSeq, nextClientSeq, FLAG_RST or FLAG_ACK, EMPTY
            )
            cleanup()
        }

        private fun finish() {
            cleanup()
        }

        private fun cleanup() {
            closed = true
            sessions.remove(key)
            runCatching { socket.close() }
        }

        fun close() {
            synchronized(lock) {
                closed = true
                runCatching { socket.close() }
            }
        }
    }

    private data class SentSegment(
        val seq: Int,
        val payload: ByteArray,
        var sentAt: Long,
        val flags: Int,
        var retries: Int = 0
    )

    private fun retransmitLoop() {
        while (running) {
            try {
                Thread.sleep(250)
            } catch (_: InterruptedException) {
                return
            }
            for (session in sessions.values.toList()) {
                runCatching { session.retransmit() }
            }
        }
    }

    // ============================================================
    // UDP
    // ============================================================
    private fun handleUdp(
        packet: ByteArray,
        offset: Int,
        length: Int,
        srcIp: ByteArray,
        dstIp: ByteArray
    ) {
        if (length < offset + 8) return
        val srcPort = readU16(packet, offset)
        val dstPort = readU16(packet, offset + 2)
        val payload = packet.copyOfRange(offset + 8, length)
        udpPool.execute {
            val socket = DatagramSocket()
            try {
                if (!protect(socket)) return@execute
                socket.soTimeout = 4000
                socket.send(
                    DatagramPacket(
                        payload, payload.size,
                        InetAddress.getByAddress(dstIp), dstPort
                    )
                )
                val response = ByteArray(65535)
                val incoming = DatagramPacket(response, response.size)
                socket.receive(incoming)
                val data = response.copyOfRange(0, incoming.length)
                sendUdp(dstIp, dstPort, srcIp, srcPort, data)
            } catch (_: Throwable) {
                // Sin respuesta: el cliente reintentará.
            } finally {
                runCatching { socket.close() }
            }
        }
    }

    // ============================================================
    // Construcción de paquetes
    // ============================================================
    private fun sendTcp(
        srcIp: ByteArray,
        srcPort: Int,
        dstIp: ByteArray,
        dstPort: Int,
        seq: Int,
        ack: Int,
        flags: Int,
        payload: ByteArray
    ) {
        val total = 20 + 20 + payload.size
        val buffer = ByteArray(total)
        writeIpHeader(buffer, total, IPPROTO_TCP, srcIp, dstIp)
        writeU16(buffer, 20, srcPort)
        writeU16(buffer, 22, dstPort)
        writeU32(buffer, 24, seq)
        writeU32(buffer, 28, ack)
        buffer[32] = 0x50
        buffer[33] = flags.toByte()
        writeU16(buffer, 34, TCP_WINDOW)
        // checksum en 36-37 se calcula abajo
        if (payload.isNotEmpty()) {
            System.arraycopy(payload, 0, buffer, 40, payload.size)
        }
        val checksum = transportChecksum(srcIp, dstIp, IPPROTO_TCP, buffer, 20, total - 20)
        writeU16(buffer, 36, checksum)
        writePacket(buffer)
    }

    private fun sendUdp(
        srcIp: ByteArray,
        srcPort: Int,
        dstIp: ByteArray,
        dstPort: Int,
        payload: ByteArray
    ) {
        val total = 20 + 8 + payload.size
        val buffer = ByteArray(total)
        writeIpHeader(buffer, total, IPPROTO_UDP, srcIp, dstIp)
        writeU16(buffer, 20, srcPort)
        writeU16(buffer, 22, dstPort)
        writeU16(buffer, 24, 8 + payload.size)
        if (payload.isNotEmpty()) {
            System.arraycopy(payload, 0, buffer, 28, payload.size)
        }
        val checksum = transportChecksum(srcIp, dstIp, IPPROTO_UDP, buffer, 20, total - 20)
        writeU16(buffer, 26, if (checksum == 0) 0xFFFF else checksum)
        writePacket(buffer)
    }

    private fun writeIpHeader(
        buffer: ByteArray,
        total: Int,
        protocol: Int,
        srcIp: ByteArray,
        dstIp: ByteArray
    ) {
        buffer[0] = 0x45
        buffer[1] = 0
        writeU16(buffer, 2, total)
        val id = synchronized(this) {
            packetId = (packetId + 1) and 0xFFFF
            packetId
        }
        writeU16(buffer, 4, id)
        writeU16(buffer, 6, 0x4000)
        buffer[8] = 64
        buffer[9] = protocol.toByte()
        writeU16(buffer, 10, 0)
        System.arraycopy(srcIp, 0, buffer, 12, 4)
        System.arraycopy(dstIp, 0, buffer, 16, 4)
        writeU16(buffer, 10, ipChecksum(buffer, 0, 20))
    }

    private fun writePacket(packet: ByteArray) {
        synchronized(writeLock) {
            val output = tunOutput ?: return
            runCatching { output.write(packet) }
        }
    }

    // ============================================================
    // Utilidades de red
    // ============================================================
    private fun parseCidr(value: String): Pair<String, Int>? {
        val parts = value.split("/")
        val address = parts.getOrNull(0)?.trim() ?: return null
        val octets = address.split(".")
        if (octets.size != 4) return null
        for (octet in octets) {
            val number = octet.toIntOrNull() ?: return null
            if (number !in 0..255) return null
        }
        val prefix = if (parts.size > 1) {
            parts[1].toIntOrNull() ?: return null
        } else {
            32
        }
        if (prefix !in 1..32) return null
        return Pair(address, prefix)
    }

    private fun keyOf(
        srcIp: ByteArray, srcPort: Int, dstIp: ByteArray, dstPort: Int
    ): String = buildString {
        append(InetAddress.getByAddress(srcIp).hostAddress).append(':').append(srcPort)
        append('-')
        append(InetAddress.getByAddress(dstIp).hostAddress).append(':').append(dstPort)
    }

    private fun readU16(buffer: ByteArray, offset: Int): Int =
        ((buffer[offset].toInt() and 0xFF) shl 8) or (buffer[offset + 1].toInt() and 0xFF)

    private fun readU32(buffer: ByteArray, offset: Int): Int =
        ((buffer[offset].toInt() and 0xFF) shl 24) or
            ((buffer[offset + 1].toInt() and 0xFF) shl 16) or
            ((buffer[offset + 2].toInt() and 0xFF) shl 8) or
            (buffer[offset + 3].toInt() and 0xFF)

    private fun writeU16(buffer: ByteArray, offset: Int, value: Int) {
        buffer[offset] = ((value ushr 8) and 0xFF).toByte()
        buffer[offset + 1] = (value and 0xFF).toByte()
    }

    private fun writeU32(buffer: ByteArray, offset: Int, value: Int) {
        buffer[offset] = ((value ushr 24) and 0xFF).toByte()
        buffer[offset + 1] = ((value ushr 16) and 0xFF).toByte()
        buffer[offset + 2] = ((value ushr 8) and 0xFF).toByte()
        buffer[offset + 3] = (value and 0xFF).toByte()
    }

    private fun ipChecksum(buffer: ByteArray, offset: Int, length: Int): Int {
        var sum = 0L
        var index = offset
        val end = offset + length
        while (index + 1 < end) {
            sum += readU16(buffer, index).toLong()
            index += 2
        }
        while (sum shr 16 != 0L) {
            sum = (sum and 0xFFFF) + (sum shr 16)
        }
        return (sum.inv() and 0xFFFF).toInt()
    }

    private fun transportChecksum(
        srcIp: ByteArray,
        dstIp: ByteArray,
        protocol: Int,
        buffer: ByteArray,
        offset: Int,
        length: Int
    ): Int {
        var sum = 0L
        sum += readU16(srcIp, 0).toLong()
        sum += readU16(srcIp, 2).toLong()
        sum += readU16(dstIp, 0).toLong()
        sum += readU16(dstIp, 2).toLong()
        sum += protocol.toLong()
        sum += length.toLong()
        var index = offset
        val end = offset + length
        while (index + 1 < end) {
            sum += readU16(buffer, index).toLong()
            index += 2
        }
        if (index < end) {
            sum += (buffer[index].toInt() and 0xFF) shl 8
        }
        while (sum shr 16 != 0L) {
            sum = (sum and 0xFFFF) + (sum shr 16)
        }
        return (sum.inv() and 0xFFFF).toInt()
    }
}
