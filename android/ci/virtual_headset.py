"""realme Buds Air 5 Pro made of software, down to the Bluetooth packets (Google's Bumble stack).

It advertises over BLE, can be found, paired and connected as a stereo headset, and answers on the realme control service
like the recorded one in android/core/src/test/resources/conformance/realme.txt. The Android emulator's virtual radio
(netsim) puts it in the same room as the emulated TV.
"""
import asyncio
import logging
import re
import threading
import time
from pathlib import Path

from bumble import a2dp, avdtp, core, hci, rfcomm
from bumble.device import AdvertisingEventProperties, AdvertisingParameters, Device, DeviceConfiguration
from bumble.pairing import PairingConfig, PairingDelegate
from bumble.transport import open_transport

NAME = "realme Buds Air 5 Pro"
SERVICE = core.UUID("0000079A-D102-11E1-9B23-00025B00A5A5")
FAST_PAIR = 0xFE2C
MODEL_ID = bytes.fromhex("f78624")
RECORDING = Path(__file__).parent.parent / "core/src/test/resources/conformance/realme.txt"
GET_NOISE, SET_NOISE = 0x010C, 0x0404
OFF, TRANSPARENCY, NOISE_CANCELLING = 1, 2, 4


def frame(command, transfer, data):
    body = bytes([0, 0]) + command.to_bytes(2, "little") + bytes([transfer]) + len(data).to_bytes(2, "little") + data
    assert len(body) < 128
    return bytes([0xAA, len(body)]) + body


def fields(raw):
    return int.from_bytes(raw[4:6], "little"), raw[6], raw[9:]


def recorded_answers():
    """What the headset answers to each question of a first connection."""
    answers, asked = {}, None
    for line in RECORDING.read_text().splitlines()[1:]:
        if line[0] in "!>":
            return answers
        command, _, data = fields(bytes.fromhex(line[2:]))
        if line[0] == "T":
            asked = (command, data)
        elif asked:
            answers[asked] = data


class PacketLog(logging.Handler):
    """The last pairing and connection packets, to print when a test fails."""

    def __init__(self):
        super().__init__(logging.DEBUG)
        self.lines = []
        logging.getLogger("bumble").setLevel(logging.DEBUG)
        logging.getLogger("bumble").addHandler(self)
        logging.getLogger("bumble").propagate = False

    def emit(self, record):
        text = re.sub(r"\x1b\[\d*m", "", record.getMessage())
        if re.search("AUTHENTICATION|IO_CAPABILITY|CONFIRMATION|PAIRING|LINK_KEY|ENCRYPTION|CONNECTION_|DISCONNECT|SDP|AVDTP|xception", text):
            self.lines.append(f"{time.strftime('%H:%M:%S')} {' '.join(text.split())[:220]}")
        if record.levelno >= logging.WARNING:
            self.lines.append(f"{record.levelname}: {text[:300]} {record.exc_info or ''}")


class VirtualHeadset:
    """Everything here runs on its own thread; the methods below can be called from any."""

    def __init__(self, transport):
        self.transport = transport
        self.noise = NOISE_CANCELLING
        self.log = []
        self.packets = PacketLog()
        self.link = None
        self.advert = None
        self.answers = recorded_answers()
        self.loop = asyncio.new_event_loop()
        threading.Thread(target=self.loop.run_forever, daemon=True).start()

    def do(self, work, seconds=30):
        return asyncio.run_coroutine_threadsafe(work, self.loop).result(seconds)

    def note(self, what):
        self.log.append(what)
        print(f"  headset: {what}", flush=True)

    def power_on(self):
        self.do(self._power_on())

    async def _power_on(self):
        source = await open_transport(self.transport)
        config = DeviceConfiguration(
            name=NAME, address=hci.Address("F0:F1:F2:F3:F4:F5"), class_of_device=0x240404, classic_enabled=True, classic_ssp_enabled=True,
            keystore="JsonKeyStore:/tmp/virtual-headset-keys.json",
        )
        self.device = device = Device.from_config_with_hci(config, source.source, source.sink)
        device.pairing_config_factory = lambda _: PairingConfig(mitm=False, delegate=PairingDelegate(PairingDelegate.NO_OUTPUT_NO_INPUT))
        control = rfcomm.Server(device)
        channel = control.listen(self._opened)
        device.sdp_service_records = {
            0x10001: a2dp.make_audio_sink_service_sdp_records(0x10001),
            0x10002: rfcomm.make_service_sdp_records(0x10002, channel, SERVICE),
        }
        self.listener = avdtp.Listener.for_device(device)
        self.listener.on("connection", self._stereo)
        device.on("connection", self._connected)
        await device.power_on()
        self.note(f"on, at {device.public_address}")

    def _connected(self, connection):
        self.note(f"connection from {connection.peer_address} over {connection.transport.name}")
        connection.on("pairing", lambda *_: self.note("paired"))
        connection.on("connection_encryption_change", lambda: self.note("encrypted"))
        connection.on("disconnection", lambda reason: self.note(f"disconnected ({reason})"))

    def _stereo(self, server):
        self.note("stereo audio link")
        codec = avdtp.MediaCodecCapabilities(
            media_type=avdtp.MediaType.AUDIO, media_codec_type=a2dp.CodecType.SBC,
            media_codec_information=a2dp.SbcMediaCodecInformation(
                sampling_frequency=a2dp.SbcMediaCodecInformation.SamplingFrequency.SF_44100 | a2dp.SbcMediaCodecInformation.SamplingFrequency.SF_48000,
                channel_mode=a2dp.SbcMediaCodecInformation.ChannelMode.MONO | a2dp.SbcMediaCodecInformation.ChannelMode.STEREO | a2dp.SbcMediaCodecInformation.ChannelMode.JOINT_STEREO,
                block_length=a2dp.SbcMediaCodecInformation.BlockLength.BL_4 | a2dp.SbcMediaCodecInformation.BlockLength.BL_8
                | a2dp.SbcMediaCodecInformation.BlockLength.BL_12 | a2dp.SbcMediaCodecInformation.BlockLength.BL_16,
                subbands=a2dp.SbcMediaCodecInformation.Subbands.S_4 | a2dp.SbcMediaCodecInformation.Subbands.S_8,
                allocation_method=a2dp.SbcMediaCodecInformation.AllocationMethod.LOUDNESS | a2dp.SbcMediaCodecInformation.AllocationMethod.SNR,
                minimum_bitpool_value=2, maximum_bitpool_value=53,
            ),
        )
        server.add_sink(codec)

    def reconnect(self):
        """Connects to the TV it is paired with, sound first, like earbuds taken out of their case."""
        self.do(self._reconnect(), 40)

    async def _reconnect(self):
        known = (await self.device.keystore.get_all())[0][0]
        connection = await self.device.connect(hci.Address(known, hci.Address.PUBLIC_DEVICE_ADDRESS), transport=core.PhysicalTransport.BR_EDR)
        await connection.authenticate()
        await connection.encrypt()
        server = await avdtp.Protocol.connect(connection)
        self.listener.set_server(connection, server)
        self._stereo(server)

    # The control service

    def _opened(self, link):
        self.note("control link")
        self.link = link
        waiting = bytearray()

        def received(data):
            waiting.extend(data)
            while len(waiting) > 2 and len(waiting) >= waiting[1] + 2:
                size = waiting[1] + 2
                command, transfer, payload = fields(bytes(waiting[:size]))
                del waiting[:size]
                link.write(frame(command | 0x8000, transfer, self._answer(command, payload)))

        link.sink = received

    def _answer(self, command, data):
        if command == SET_NOISE:
            self.noise = data[2]
            self.note(f"noise mode set to {self.noise}")
            return b"\0"
        if command == GET_NOISE:
            return bytes([0, 1, 1, self.noise])
        return self.answers.get((command, data), b"\0")

    def press_noise_button(self, mode):
        self.noise = mode
        self.loop.call_soon_threadsafe(self.link.write, frame(0x0204, 0xF0, bytes([3, 1, 1, mode])))

    # Being found

    def advertise(self, payload):
        """Fast Pair service data: the model ID while in pairing mode, account data and battery otherwise."""
        self.stop_advertising()
        data = bytes(core.AdvertisingData([(core.AdvertisingData.SERVICE_DATA_16_BIT_UUID, FAST_PAIR.to_bytes(2, "little") + payload)]))
        # The virtual radio has no distance: signals arrive as strong as they were sent. This is a headset half a metre away.
        parameters = AdvertisingParameters(
            AdvertisingEventProperties(is_legacy=True, is_connectable=True, is_scannable=True), 100, 100, advertising_tx_power=-48 & 0xFF,   # Bumble packs this signed field as unsigned
        )
        self.advert = self.do(self.device.create_advertising_set(parameters, advertising_data=data))

    def stop_advertising(self):
        if self.advert:
            self.do(self.advert.stop())
            self.do(self.advert.remove())
            self.advert = None

    def pairing_mode(self, on):
        self.do(self.device.set_discoverable(on))
        self.do(self.device.set_connectable(True))
        if on:
            self.advertise(MODEL_ID)
        else:
            self.stop_advertising()
