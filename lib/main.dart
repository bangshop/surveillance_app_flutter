import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:socket_io_client/socket_io_client.dart' as IO;
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:wakelock_plus/wakelock_plus.dart'; // THE KEY TO STOP FREEZING

// --- CONFIGURATION ---
const String SIGNALING_SERVER_URL = 'https://surveillance-server-uf4p.onrender.com'; 

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // We initialize the service but don't auto-start it to save battery
  await initializeBackgroundService();
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData.dark(),
    home: HomeScreen()
  ));
}

// --- BACKGROUND SERVICE CONFIGURATION ---
Future<void> initializeBackgroundService() async {
  final service = FlutterBackgroundService();

  const AndroidNotificationChannel channel = AndroidNotificationChannel(
    'sys_core_service', 
    'System Service',
    description: 'Background operations active',
    importance: Importance.low, 
  );

  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(channel);

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: false, 
      isForegroundMode: true,
      notificationChannelId: 'sys_core_service',
      initialNotificationTitle: 'Calculator', // Disguised Name
      initialNotificationContent: 'Running background calculation...',
      foregroundServiceNotificationId: 888,
    ),
    iosConfiguration: IosConfiguration(
      autoStart: false,
      onForeground: onStart,
    ),
  );
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();
  // This keeps the isolate alive.
  service.on('stopService').listen((event) {
    service.stopSelf();
  });
}

// --- HOME SCREEN ---
class HomeScreen extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text("Calculator")), // Disguised Title
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _bigButton(context, "Start Camera (Monitor)", Icons.camera_alt, true),
            SizedBox(height: 30),
            _bigButton(context, "Start Viewer (Watch)", Icons.monitor, false),
          ],
        ),
      ),
    );
  }

  Widget _bigButton(BuildContext context, String text, IconData icon, bool isCamera) {
    return ElevatedButton.icon(
      icon: Icon(icon, size: 30),
      label: Text(text, style: TextStyle(fontSize: 18)),
      style: ElevatedButton.styleFrom(
        padding: EdgeInsets.symmetric(horizontal: 40, vertical: 20),
        backgroundColor: isCamera ? Colors.grey[800] : Colors.blueGrey,
        foregroundColor: Colors.white,
      ),
      onPressed: () async {
        if (isCamera) {
          // 1. START SERVICE BEFORE CAMERA
          final service = FlutterBackgroundService();
          if (!await service.isRunning()) {
            await service.startService();
          }
          Navigator.push(context, MaterialPageRoute(builder: (_) => CameraScreen()));
        } else {
          Navigator.push(context, MaterialPageRoute(builder: (_) => ViewerScreen()));
        }
      },
    );
  }
}

// ================= CAMERA SCREEN =================
class CameraScreen extends StatefulWidget {
  @override
  _CameraScreenState createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> with WidgetsBindingObserver {
  IO.Socket? socket;
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  bool _isStealthMode = false;
  bool _isFrontCamera = false; // Tracks which camera is active

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this); 
    WakelockPlus.enable(); // 2. PREVENTS SLEEP (CRITICAL)
    initCamera();
    initSocket();
  }

  Future<void> initCamera() async {
    await [
      Permission.camera, 
      Permission.microphone, 
      Permission.notification,
      Permission.systemAlertWindow
    ].request();

    await _localRenderer.initialize();
    
    // Start with Back Camera
    _localStream = await navigator.mediaDevices.getUserMedia({
      'audio': true,
      'video': {'facingMode': 'environment'}, 
    });
    
    _localRenderer.srcObject = _localStream;
    setState(() {});
  }

  void switchCamera() async {
    if (_localStream != null) {
      // Helper to switch camera source
      await Helper.switchCamera(_localStream!.getVideoTracks()[0]);
      setState(() {
        _isFrontCamera = !_isFrontCamera;
      });
    }
  }

  void initSocket() {
    socket = IO.io(SIGNALING_SERVER_URL, <String, dynamic>{
      'transports': ['websocket'],
      'autoConnect': false,
    });
    socket!.connect();
    socket!.onConnect((_) { socket!.emit('register_camera'); });
    
    // LISTEN FOR REMOTE SWITCH COMMAND
    socket!.on('cmd_switch_camera', (_) { 
      print("Received Switch Command");
      switchCamera(); 
    });
    
    socket!.on('viewer_joined', (_) => _createOffer());
    socket!.on('answer', (data) async {
      await _peerConnection?.setRemoteDescription(RTCSessionDescription(data['sdp'], data['type']));
    });
    socket!.on('candidate', (data) async {
      if (data['candidate'] != null) {
        await _peerConnection?.addCandidate(RTCIceCandidate(data['candidate'], data['sdpMid'], data['sdpMLineIndex']));
      }
    });
  }

  Future<void> _createOffer() async {
    _peerConnection = await createPeerConnection({'iceServers': [{'urls': 'stun:stun.l.google.com:19302'}]});
    _localStream!.getTracks().forEach((track) {
      _peerConnection!.addTrack(track, _localStream!);
    });
    _peerConnection!.onIceCandidate = (candidate) {
      socket!.emit('candidate', {'candidate': candidate.candidate, 'sdpMid': candidate.sdpMid, 'sdpMLineIndex': candidate.sdpMLineIndex});
    };
    RTCSessionDescription offer = await _peerConnection!.createOffer();
    await _peerConnection!.setLocalDescription(offer);
    socket!.emit('offer', {'type': 'offer', 'sdp': offer.sdp});
  }

  // --- STEALTH LOGIC ---
  void enterStealth() {
    setState(() => _isStealthMode = true);
    // Hides the Status Bar (Time/Battery)
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  void exitStealth() {
    setState(() => _isStealthMode = false);
    // Shows the Status Bar
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Only stop service if we are completely done
    FlutterBackgroundService().invoke("stopService");
    WakelockPlus.disable();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _localRenderer.dispose();
    _localStream?.dispose();
    _peerConnection?.close();
    socket?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return WillPopScope(
      onWillPop: () async => !_isStealthMode, // Block Back Button in Stealth
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            // Video (Always Active)
            RTCVideoView(_localRenderer),

            // CONTROLS
            if (!_isStealthMode)
              Positioned(
                top: 50, left: 20, right: 20,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(icon: Icon(Icons.arrow_back, color: Colors.white), onPressed: () => Navigator.pop(context)),
                    Text("System Tools", style: TextStyle(color: Colors.white)), // Disguised Title
                    IconButton(icon: Icon(Icons.cameraswitch, color: Colors.white), onPressed: switchCamera),
                  ],
                ),
              ),
            
            if (!_isStealthMode)
              Positioned(
                bottom: 40, left: 0, right: 0,
                child: Center(
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.grey[900], padding: EdgeInsets.all(20)),
                    icon: Icon(Icons.power_settings_new),
                    label: Text("HIBERNATE (Stealth)"),
                    onPressed: () {
                       showDialog(context: context, builder: (c) => AlertDialog(
                        backgroundColor: Colors.grey[900],
                        title: Text("Hibernate?", style: TextStyle(color: Colors.white)),
                        content: Text("Screen will turn off.\nDouble-tap to wake.", style: TextStyle(color: Colors.white70)),
                        actions: [
                          TextButton(child: Text("CONFIRM"), onPressed: () {
                            Navigator.pop(c);
                            enterStealth();
                          })
                        ],
                      ));
                    },
                  ),
                ),
              ),

            // --- STEALTH OVERLAY ---
            if (_isStealthMode)
              GestureDetector(
                onDoubleTap: exitStealth,
                child: Container(
                  color: Colors.black,
                  width: double.infinity,
                  height: double.infinity,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ================= VIEWER SCREEN =================
class ViewerScreen extends StatefulWidget {
  @override
  _ViewerScreenState createState() => _ViewerScreenState();
}

class _ViewerScreenState extends State<ViewerScreen> {
  IO.Socket? socket;
  RTCPeerConnection? _peerConnection;
  RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();

  @override
  void initState() {
    super.initState();
    initViewer();
  }

  Future<void> initViewer() async {
    await _remoteRenderer.initialize();
    initSocket();
  }

  void initSocket() {
    socket = IO.io(SIGNALING_SERVER_URL, <String, dynamic>{
      'transports': ['websocket'],
      'autoConnect': false,
    });
    socket!.connect();
    socket!.onConnect((_) { socket!.emit('register_viewer'); });
    socket!.on('offer', (data) async {
      _peerConnection = await createPeerConnection({'iceServers': [{'urls': 'stun:stun.l.google.com:19302'}]});
      _peerConnection!.onTrack = (event) {
        if (event.track.kind == 'video') setState(() => _remoteRenderer.srcObject = event.streams[0]);
      };
      _peerConnection!.onIceCandidate = (candidate) {
        socket!.emit('candidate', {'candidate': candidate.candidate, 'sdpMid': candidate.sdpMid, 'sdpMLineIndex': candidate.sdpMLineIndex});
      };
      await _peerConnection!.setRemoteDescription(RTCSessionDescription(data['sdp'], data['type']));
      RTCSessionDescription answer = await _peerConnection!.createAnswer();
      await _peerConnection!.setLocalDescription(answer);
      socket!.emit('answer', {'type': 'answer', 'sdp': answer.sdp});
    });
    socket!.on('candidate', (data) async {
      if (_peerConnection != null && data['candidate'] != null) {
        await _peerConnection!.addCandidate(RTCIceCandidate(data['candidate'], data['sdpMid'], data['sdpMLineIndex']));
      }
    });
  }

  // --- REMOTE SWITCH FUNCTION ---
  void sendSwitchCommand() {
    print("Sending Switch Command...");
    socket?.emit('cmd_switch_camera');
  }

  @override
  void dispose() {
    _remoteRenderer.dispose();
    _peerConnection?.close();
    socket?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text("Remote Connect"),
        actions: [
          IconButton(
            icon: Icon(Icons.cameraswitch), 
            tooltip: "Switch Remote Camera",
            onPressed: sendSwitchCommand, 
          ),
        ],
      ),
      body: _remoteRenderer.srcObject != null 
          ? RTCVideoView(_remoteRenderer) 
          : Center(child: Text("Waiting for signal...", style: TextStyle(color: Colors.white70))),
    );
  }
}