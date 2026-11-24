import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';

import 'firebase_options.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // Fuerza "long polling" en web: evita que redes/antivirus que bloquean la
  // conexión continua de Firestore dejen la app esperando para siempre.
  FirebaseFirestore.instance.settings = const Settings(
    persistenceEnabled: false,
    webExperimentalForceLongPolling: true,
  );

  final usuarioInicial = await AuthFirebase.sesionGuardada();
  // Al volver del pago en Wompi (en el navegador), la dirección trae ?id=<transacción>.
  final idPago = Uri.base.queryParameters['id'];
  final idValido = idPago != null && RegExp(r'^[A-Za-z0-9_\-]{6,80}$').hasMatch(idPago);
  runApp(MyApp(usuarioInicial: usuarioInicial, idPagoInicial: idValido ? idPago : null));
}

class MyApp extends StatelessWidget {
  /// Si hay una sesión guardada, la app abre directo en la pantalla de esa persona.
  final UsuarioRegistrado? usuarioInicial;

  /// Si venimos de pagar en Wompi, aquí llega el id de la transacción a verificar.
  final String? idPagoInicial;

  const MyApp({super.key, this.usuarioInicial, this.idPagoInicial});

  static const Color azulPrincipal = Color(0xFF0C56C8);
  static const Color azulOscuro = Color(0xFF083B8A);
  static const Color verdeConductor = Color(0xFFCCFF00);

  Widget _pantallaInicial() {
    final u = usuarioInicial;
    final Widget normal = u == null ? const Portada() : pantallaPorRol(u);
    final id = idPagoInicial;
    if (id != null) return PantallaResultadoPago(idTransaccion: id, siguiente: normal);
    return normal;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Rapxi',
      theme: ThemeData(
        fontFamily: 'Roboto',
        useMaterial3: true,
      ),
      home: _pantallaInicial(),
    );
  }
}

// ----------------------------------------------------
// 0. FIREBASE: USUARIOS, SESION Y VIAJES
// ----------------------------------------------------

/// Datos de una persona registrada (pasajero o conductor), guardados en Firestore.
/// La contraseña ya no se maneja aquí: la guarda y verifica Firebase Auth.
class UsuarioRegistrado {
  final String uid; // id de Firebase Auth / documento en Firestore
  final String rol; // "Pasajero" o "Conductor"
  final String nombre;
  final String usuario;
  final String? cedula; // número de documento (solo conductores)
  final String? tipoDocumento; // solo conductores
  final String? telefono;
  final String? correo;
  final String? placa; // solo conductores
  final String? marca; // solo conductores
  final String? modelo; // solo conductores
  final String? color; // solo conductores
  final String? licenciaNumero; // solo conductores
  final String? licenciaVence; // AAAA-MM-DD, solo conductores
  final String? soatNumero; // solo conductores
  final String? soatVence; // AAAA-MM-DD, solo conductores
  final String? estado; // conductores: pendiente / aprobado / rechazado
  final String? motivoRechazo; // opcional, lo escribe quien revisa
  final String? mensajeRevision; // mensaje del administrador para el conductor
  final String? notaInterna; // nota privada del administrador
  final String? revisadoPor; // usuario del administrador que revisó
  final String? fechaRevision; // fecha y hora de la revisión (ISO)

  const UsuarioRegistrado({
    required this.uid,
    required this.rol,
    required this.nombre,
    required this.usuario,
    this.cedula,
    this.tipoDocumento,
    this.telefono,
    this.correo,
    this.placa,
    this.marca,
    this.modelo,
    this.color,
    this.licenciaNumero,
    this.licenciaVence,
    this.soatNumero,
    this.soatVence,
    this.estado,
    this.motivoRechazo,
    this.mensajeRevision,
    this.notaInterna,
    this.revisadoPor,
    this.fechaRevision,
  });

  /// Las cuentas anteriores a este sistema no tienen estado: se consideran aprobadas.
  String get estadoCuenta {
    final e = estado;
    return (e == null || e.isEmpty) ? 'aprobado' : e;
  }

  static bool _vencida(String? iso) {
    if (iso == null) return false;
    final f = DateTime.tryParse(iso);
    if (f == null) return false;
    return DateTime.now().isAfter(DateTime(f.year, f.month, f.day, 23, 59, 59));
  }

  bool get licenciaVencida => _vencida(licenciaVence);
  bool get soatVencido => _vencida(soatVence);

  /// Un conductor solo recibe viajes si está aprobado y tiene licencia y SOAT vigentes.
  bool get puedeRecibirViajes =>
      estadoCuenta == 'aprobado' && !licenciaVencida && !soatVencido;

  /// Texto corto de la moto, ej. "Bajaj Boxer (roja)".
  String get descripcionMoto {
    final base = [marca, modelo]
        .where((p) => p != null && p.trim().isNotEmpty)
        .map((p) => p!.trim())
        .join(' ');
    final c = color?.trim() ?? '';
    if (base.isEmpty) return c;
    return c.isEmpty ? base : '$base ($c)';
  }

  Map<String, dynamic> toMap() => {
        'rol': rol,
        'nombre': nombre,
        'usuario': usuario,
        'cedula': cedula,
        'tipoDocumento': tipoDocumento,
        'telefono': telefono,
        'correo': correo,
        'placa': placa,
        'marca': marca,
        'modelo': modelo,
        'color': color,
        'licenciaNumero': licenciaNumero,
        'licenciaVence': licenciaVence,
        'soatNumero': soatNumero,
        'soatVence': soatVence,
        'estado': estado,
        'motivoRechazo': motivoRechazo,
        'mensajeRevision': mensajeRevision,
        'notaInterna': notaInterna,
        'revisadoPor': revisadoPor,
        'fechaRevision': fechaRevision,
      };

  factory UsuarioRegistrado.fromMap(String uid, Map<String, dynamic> j) {
    return UsuarioRegistrado(
      uid: uid,
      rol: j['rol'] as String,
      nombre: j['nombre'] as String,
      usuario: j['usuario'] as String,
      cedula: j['cedula'] as String?,
      tipoDocumento: j['tipoDocumento'] as String?,
      telefono: j['telefono'] as String?,
      correo: j['correo'] as String?,
      placa: j['placa'] as String?,
      marca: j['marca'] as String?,
      modelo: j['modelo'] as String?,
      color: j['color'] as String?,
      licenciaNumero: j['licenciaNumero'] as String?,
      licenciaVence: j['licenciaVence'] as String?,
      soatNumero: j['soatNumero'] as String?,
      soatVence: j['soatVence'] as String?,
      estado: j['estado'] as String?,
      motivoRechazo: j['motivoRechazo'] as String?,
      mensajeRevision: j['mensajeRevision'] as String?,
      notaInterna: j['notaInterna'] as String?,
      revisadoPor: j['revisadoPor'] as String?,
      fechaRevision: j['fechaRevision'] as String?,
    );
  }
}

/// Reemplaza a la antigua AuthLocal. Usa Firebase Auth (correo/contraseña) +
/// Firestore (colección 'usuarios') para el perfil de cada persona.
/// Así un pasajero y un conductor en celulares distintos comparten los mismos datos.
class AuthFirebase {
  AuthFirebase._();

  static final FirebaseAuth _auth = FirebaseAuth.instance;
  static final CollectionReference<Map<String, dynamic>> _usuarios =
      FirebaseFirestore.instance.collection('usuarios');

  /// Tiempo máximo que esperamos a Firebase antes de mostrar un error.
  static const Duration _espera = Duration(seconds: 10);

  static Future<T> _conTiempo<T>(Future<T> operacion, String paso) {
    return operacion.timeout(
      _espera,
      onTimeout: () => throw Exception(
        'Tiempo de espera agotado al $paso. Revisa tu conexión a internet.',
      ),
    );
  }

  static String _correoInterno(String usuario, String rol) =>
      '${usuario.trim().toLowerCase()}_${rol.toLowerCase()}@rapxi.app';

  static String _mensajeAuth(String codigo) {
    switch (codigo) {
      case 'email-already-in-use':
        return 'Ese usuario ya está en uso. Elige otro.';
      case 'weak-password':
        return 'La contraseña es muy débil: Firebase exige mínimo 6 caracteres.';
      case 'operation-not-allowed':
        return 'El acceso con correo/contraseña no está habilitado en Firebase.';
      case 'network-request-failed':
        return 'No hay conexión con Firebase. Revisa tu internet.';
      default:
        return 'Error de Firebase Auth: $codigo';
    }
  }

  /// Si Firestore no responde devuelve false: Firebase Auth ya rechaza por sí
  /// solo un usuario repetido al momento de registrar.
  static Future<bool> usuarioExiste(String usuario, String rol) async {
    try {
      final q = await _conTiempo(
        _usuarios
            .where('usuario', isEqualTo: usuario)
            .where('rol', isEqualTo: rol)
            .limit(1)
            .get(),
        'verificar el usuario',
      );
      return q.docs.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> cedulaRegistrada(String cedula) async {
    try {
      final q = await _conTiempo(
        _usuarios.where('cedula', isEqualTo: cedula).limit(1).get(),
        'verificar la cédula',
      );
      return q.docs.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Crea la cuenta en Firebase Auth y guarda el perfil en Firestore.
  static Future<UsuarioRegistrado> registrar({
    required String rol,
    required String nombre,
    required String usuario,
    required String password,
    String? cedula,
    String? tipoDocumento,
    String? telefono,
    String? correo,
    String? placa,
    String? marca,
    String? modelo,
    String? color,
    String? licenciaNumero,
    String? licenciaVence,
    String? soatNumero,
    String? soatVence,
    String? estado,
  }) async {
    UserCredential cred;
    try {
      cred = await _conTiempo(
        _auth.createUserWithEmailAndPassword(
          email: _correoInterno(usuario, rol),
          password: password,
        ),
        'crear la cuenta',
      );
    } on FirebaseAuthException catch (e) {
      throw Exception(_mensajeAuth(e.code));
    }

    final uid = cred.user!.uid;
    final Map<String, dynamic> datos = {
      'rol': rol,
      'nombre': nombre,
      'usuario': usuario,
      'cedula': cedula,
      'tipoDocumento': tipoDocumento,
      'telefono': telefono,
      'correo': correo,
      'placa': placa,
      'marca': marca,
      'modelo': modelo,
      'color': color,
      'licenciaNumero': licenciaNumero,
      'licenciaVence': licenciaVence,
      'soatNumero': soatNumero,
      'soatVence': soatVence,
      'estado': estado,
    };

    try {
      await _conTiempo(_usuarios.doc(uid).set(datos), 'guardar el perfil');
    } catch (e) {
      // Si el perfil no se guardó, borramos la cuenta recién creada para que
      // se pueda volver a intentar con el mismo usuario.
      try {
        await _conTiempo(cred.user!.delete(), 'limpiar la cuenta');
      } catch (_) {}
      rethrow;
    }
    return UsuarioRegistrado.fromMap(uid, datos);
  }

  /// Permite iniciar sesión con el usuario, o (solo conductores) con la cédula.
  static Future<UsuarioRegistrado?> iniciarSesion({
    required String identificador,
    required String password,
    required String rol,
  }) async {
    try {
      UserCredential cred;
      try {
        cred = await _conTiempo(
          _auth.signInWithEmailAndPassword(
            email: _correoInterno(identificador, rol),
            password: password,
          ),
          'iniciar sesión',
        );
      } on FirebaseAuthException {
        // Quizá escribió la cédula en vez del usuario: buscamos su usuario.
        final q = await _conTiempo(
          _usuarios
              .where('cedula', isEqualTo: identificador)
              .where('rol', isEqualTo: rol)
              .limit(1)
              .get(),
          'buscar la cédula',
        );
        if (q.docs.isEmpty) return null;
        final usuarioReal = q.docs.first.data()['usuario'] as String;
        cred = await _conTiempo(
          _auth.signInWithEmailAndPassword(
            email: _correoInterno(usuarioReal, rol),
            password: password,
          ),
          'iniciar sesión',
        );
      }

      final doc = await _conTiempo(
        _usuarios.doc(cred.user!.uid).get(),
        'cargar el perfil',
      );
      if (!doc.exists) return null;
      return UsuarioRegistrado.fromMap(doc.id, doc.data()!);
    } catch (_) {
      return null;
    }
  }

  /// Roles con los que existe un usuario (vacío si no existe).
  /// Devuelve null si no se pudo consultar (por ejemplo, sin internet).
  static Future<Set<String>?> _rolesDeUsuario(String usuario) async {
    try {
      final roles = <String>{};
      final variantes = <String>{usuario, usuario.toLowerCase()};
      for (final u in variantes) {
        final q = await _conTiempo(
          _usuarios.where('usuario', isEqualTo: u).get(),
          'verificar el usuario',
        );
        for (final d in q.docs) {
          final rol = d.data()['rol'];
          if (rol is String) roles.add(rol);
        }
      }
      return roles;
    } catch (_) {
      return null;
    }
  }

  /// Igual que iniciarSesion, pero cuando falla explica QUÉ pasó
  /// (usuario que no existe, contraseña incorrecta, sin internet, etc.)
  /// y en qué campo hay que mostrar el mensaje.
  static Future<ResultadoLogin> iniciarSesionDetallado({
    required String usuario,
    required String password,
    required String rol,
  }) async {
    String? uid;
    try {
      final cred = await _conTiempo(
        _auth.signInWithEmailAndPassword(
          email: _correoInterno(usuario, rol),
          password: password,
        ),
        'iniciar sesión',
      );
      uid = cred.user?.uid;
    } on FirebaseAuthException catch (e) {
      switch (e.code) {
        case 'network-request-failed':
          return const ResultadoLogin.error(
            'general',
            'No hay conexión con internet. Revisa tu red e inténtalo de nuevo.',
          );
        case 'too-many-requests':
          return const ResultadoLogin.error(
            'general',
            'Demasiados intentos fallidos. Espera unos minutos e inténtalo otra vez.',
          );
        case 'user-disabled':
          return const ResultadoLogin.error(
            'general',
            'Esta cuenta fue deshabilitada. Comunícate con el administrador.',
          );
        case 'operation-not-allowed':
          return const ResultadoLogin.error(
            'general',
            'El acceso con usuario y contraseña no está habilitado en Firebase.',
          );
      }
      // Cualquier otro código significa credenciales inválidas: averiguamos cuál falló.
    } catch (_) {
      return const ResultadoLogin.error(
        'general',
        'No se pudo conectar con el servidor. Revisa tu internet e inténtalo de nuevo.',
      );
    }

    if (uid == null) {
      final roles = await _rolesDeUsuario(usuario);
      if (roles == null) {
        return const ResultadoLogin.error(
          'general',
          'No se pudo verificar tus datos. Revisa tu internet e inténtalo de nuevo.',
        );
      }

      // El administrador entra por la misma puerta que el pasajero (cédula vacía).
      final existeEnEsteRol = roles.contains(rol) ||
          (rol == 'Pasajero' && roles.contains('Administrador'));
      if (existeEnEsteRol) {
        return const ResultadoLogin.error(
          'password',
          'La contraseña es incorrecta. Inténtalo de nuevo.',
        );
      }

      if (roles.isNotEmpty) {
        return rol == 'Pasajero'
            ? const ResultadoLogin.error(
                'cedula',
                'Ese usuario es de un conductor. Escribe también tu cédula para entrar.',
              )
            : const ResultadoLogin.error(
                'cedula',
                'Ese usuario es de un pasajero. Deja la cédula vacía para entrar.',
              );
      }

      return const ResultadoLogin.error(
        'usuario',
        'No encontramos ese usuario. Revisa cómo lo escribiste o regístrate primero.',
      );
    }

    try {
      final doc = await _conTiempo(_usuarios.doc(uid).get(), 'cargar el perfil');
      if (!doc.exists) {
        await _auth.signOut();
        return const ResultadoLogin.error(
          'general',
          'Tu cuenta existe pero no tiene perfil guardado. Comunícate con el administrador.',
        );
      }
      return ResultadoLogin.ok(UsuarioRegistrado.fromMap(doc.id, doc.data()!));
    } catch (_) {
      return const ResultadoLogin.error(
        'general',
        'No se pudo cargar tu perfil. Revisa tu internet e inténtalo de nuevo.',
      );
    }
  }
  /// (Administrador) Lista a todos los conductores registrados.
  static Future<List<UsuarioRegistrado>> listarConductores() async {
    final q = await _conTiempo(
      _usuarios.where('rol', isEqualTo: 'Conductor').get(),
      'cargar los conductores',
    );
    final lista = <UsuarioRegistrado>[];
    for (final d in q.docs) {
      try {
        lista.add(UsuarioRegistrado.fromMap(d.id, d.data()));
      } catch (_) {
        // Si un documento está incompleto, lo saltamos para no dañar toda la lista.
      }
    }
    lista.sort((a, b) => a.nombre.toLowerCase().compareTo(b.nombre.toLowerCase()));
    return lista;
  }

  /// (Administrador) Cambia campos del perfil de otra persona.
  static Future<void> actualizarPerfil(String uid, Map<String, dynamic> cambios) {
    return _conTiempo(_usuarios.doc(uid).update(cambios), 'guardar los cambios');
  }

  static Future<void> cerrarSesion() => _auth.signOut();

  /// Firebase Auth ya recuerda la sesión solo; aquí solo traemos el perfil.
  static Future<UsuarioRegistrado?> sesionGuardada() async {
    final user = _auth.currentUser;
    if (user == null) return null;
    try {
      final doc = await _conTiempo(
        _usuarios.doc(user.uid).get(),
        'cargar la sesión guardada',
      );
      if (!doc.exists) return null;
      return UsuarioRegistrado.fromMap(doc.id, doc.data()!);
    } catch (_) {
      return null;
    }
  }
}

// ----------------------------------------------------
// 0.1 TARIFAS Y DISTANCIAS
// ----------------------------------------------------

class Tarifas {
  Tarifas._();

  static const int base = 3000;
  static const int porKm = 1000;
  static const double factorCalle = 1.3;
  static const double velocidadKmh = 25;
  static const double aceleracionDemo = 8;

  static double kmPorCalle(LatLng a, LatLng b) => distanciaKm(a, b) * factorCalle;

  static int precioSugerido(double kmCalle) {
    final bruto = base + kmCalle * porKm;
    final redondeado = (bruto / 500).round() * 500;
    return math.max(base, redondeado);
  }

  static int minutos(double kmCalle) {
    return math.max(1, (kmCalle / velocidadKmh * 60).ceil());
  }
}

double _aRadianes(double grados) => grados * math.pi / 180;

double distanciaKm(LatLng a, LatLng b) {
  const radioTierraKm = 6371.0;
  final dLat = _aRadianes(b.latitude - a.latitude);
  final dLon = _aRadianes(b.longitude - a.longitude);
  final s1 = math.sin(dLat / 2);
  final s2 = math.sin(dLon / 2);
  final h = s1 * s1 +
      math.cos(_aRadianes(a.latitude)) * math.cos(_aRadianes(b.latitude)) * s2 * s2;
  return 2 * radioTierraKm * math.asin(math.sqrt(h));
}

LatLng mezclarPuntos(LatLng a, LatLng b, double t) {
  return LatLng(
    a.latitude + (b.latitude - a.latitude) * t,
    a.longitude + (b.longitude - a.longitude) * t,
  );
}

/// Punto que está a la fracción [t] (0 a 1) del recorrido de una ruta,
/// avanzando por las calles (tramo por tramo) en vez de en línea recta.
LatLng puntoEnRuta(List<LatLng> ruta, double t) {
  if (ruta.length == 1 || t <= 0) return ruta.first;
  if (t >= 1) return ruta.last;

  final tramos = <double>[];
  double total = 0;
  for (var i = 0; i < ruta.length - 1; i++) {
    final d = distanciaKm(ruta[i], ruta[i + 1]);
    tramos.add(d);
    total += d;
  }
  if (total == 0) return ruta.last;

  var objetivo = total * t;
  for (var i = 0; i < tramos.length; i++) {
    if (objetivo <= tramos[i] || i == tramos.length - 1) {
      final f = tramos[i] == 0 ? 1.0 : (objetivo / tramos[i]).clamp(0.0, 1.0).toDouble();
      return mezclarPuntos(ruta[i], ruta[i + 1], f);
    }
    objetivo -= tramos[i];
  }
  return ruta.last;
}

List<double> _limitesDe(List<LatLng> puntos) {
  double minLat = puntos.first.latitude;
  double maxLat = puntos.first.latitude;
  double minLng = puntos.first.longitude;
  double maxLng = puntos.first.longitude;
  for (final p in puntos) {
    minLat = math.min(minLat, p.latitude);
    maxLat = math.max(maxLat, p.latitude);
    minLng = math.min(minLng, p.longitude);
    maxLng = math.max(maxLng, p.longitude);
  }
  return [minLat, maxLat, minLng, maxLng];
}

LatLng centroDePuntos(List<LatLng> puntos) {
  final l = _limitesDe(puntos);
  return LatLng((l[0] + l[1]) / 2, (l[2] + l[3]) / 2);
}

double zoomParaPuntos(List<LatLng> puntos) {
  final l = _limitesDe(puntos);
  final km = distanciaKm(LatLng(l[0], l[2]), LatLng(l[1], l[3]));
  if (km < 0.4) return 16;
  if (km < 0.8) return 15;
  if (km < 1.6) return 14;
  if (km < 3.2) return 13;
  if (km < 6.4) return 12;
  if (km < 12.8) return 11;
  return 10;
}

enum EstadoViaje { pendiente, contraoferta, aceptado, finalizado, cancelado }

enum FaseMoto { alPasajero, enViaje, terminado }

class Viaje {
  final String id; // id del documento en Firestore ("" antes de crearse)
  final String pasajeroUsuario;
  final String pasajeroNombre;
  final String destino;
  final String metodoPago;
  final LatLng origen;
  final LatLng? destinoPunto;
  final DateTime fecha;
  final List<Map<String, String>> mensajes;

  int? precio;
  int? contraoferta;
  EstadoViaje estado;
  String? conductorUsuario;
  String? conductorNombre;
  String? placaConductor;
  String? modeloConductor;
  int? calificacion;
  DateTime? horaAceptado;
  DateTime? fechaFin;
  LatLng? motoInicio;
  String? pagoEstado; // pendiente / pagado / pagado_manual / rechazado
  String? pagoReferencia; // referencia del último intento de pago en línea
  String? pagoTransaccion; // id de la transacción en Wompi

  // Solo en memoria (NO se guardan en Firestore): rutas por las calles que la
  // pantalla del viaje calcula con OSRM para que la moto siga las calles.
  List<LatLng>? rutaLlegada; // de la moto hasta el pasajero
  List<LatLng>? rutaViaje; // del pasajero hasta el destino
  double? kmLlegadaReal;
  double? kmViajeReal;

  Viaje({
    required this.id,
    required this.pasajeroUsuario,
    required this.pasajeroNombre,
    required this.destino,
    required this.metodoPago,
    required this.origen,
    required this.fecha,
    this.destinoPunto,
    this.precio,
    this.contraoferta,
    this.estado = EstadoViaje.pendiente,
    this.conductorUsuario,
    this.conductorNombre,
    this.placaConductor,
    this.modeloConductor,
    this.calificacion,
    this.horaAceptado,
    this.fechaFin,
    this.motoInicio,
    this.pagoEstado,
    this.pagoReferencia,
    this.pagoTransaccion,
    List<Map<String, String>>? mensajes,
  }) : mensajes = mensajes ?? [];

  Map<String, dynamic> toMap() => {
        'pasajeroUsuario': pasajeroUsuario,
        'pasajeroNombre': pasajeroNombre,
        'destino': destino,
        'metodoPago': metodoPago,
        'origen': GeoPoint(origen.latitude, origen.longitude),
        'destinoPunto': destinoPunto == null
            ? null
            : GeoPoint(destinoPunto!.latitude, destinoPunto!.longitude),
        'fecha': Timestamp.fromDate(fecha),
        'mensajes': mensajes,
        'precio': precio,
        'contraoferta': contraoferta,
        'estado': estado.index,
        'conductorUsuario': conductorUsuario,
        'conductorNombre': conductorNombre,
        'placaConductor': placaConductor,
        'modeloConductor': modeloConductor,
        'calificacion': calificacion,
        'horaAceptado': horaAceptado == null ? null : Timestamp.fromDate(horaAceptado!),
        'fechaFin': fechaFin == null ? null : Timestamp.fromDate(fechaFin!),
        'motoInicio': motoInicio == null
            ? null
            : GeoPoint(motoInicio!.latitude, motoInicio!.longitude),
        'pagoEstado': pagoEstado,
        'pagoReferencia': pagoReferencia,
        'pagoTransaccion': pagoTransaccion,
      };

  factory Viaje.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final j = doc.data()!;
    LatLng punto(GeoPoint p) => LatLng(p.latitude, p.longitude);

    return Viaje(
      id: doc.id,
      pasajeroUsuario: j['pasajeroUsuario'] as String,
      pasajeroNombre: j['pasajeroNombre'] as String,
      destino: j['destino'] as String,
      metodoPago: j['metodoPago'] as String,
      origen: punto(j['origen'] as GeoPoint),
      destinoPunto: j['destinoPunto'] == null ? null : punto(j['destinoPunto'] as GeoPoint),
      fecha: (j['fecha'] as Timestamp).toDate(),
      mensajes: (j['mensajes'] as List? ?? [])
          .map((m) => Map<String, String>.from(m as Map))
          .toList(),
      precio: j['precio'] as int?,
      contraoferta: j['contraoferta'] as int?,
      estado: EstadoViaje.values[j['estado'] as int],
      conductorUsuario: j['conductorUsuario'] as String?,
      conductorNombre: j['conductorNombre'] as String?,
      placaConductor: j['placaConductor'] as String?,
      modeloConductor: j['modeloConductor'] as String?,
      calificacion: j['calificacion'] as int?,
      horaAceptado: (j['horaAceptado'] as Timestamp?)?.toDate(),
      fechaFin: (j['fechaFin'] as Timestamp?)?.toDate(),
      motoInicio: j['motoInicio'] == null ? null : punto(j['motoInicio'] as GeoPoint),
      pagoEstado: j['pagoEstado'] as String?,
      pagoReferencia: j['pagoReferencia'] as String?,
      pagoTransaccion: j['pagoTransaccion'] as String?,
    );
  }

  bool get esActivo =>
      estado == EstadoViaje.pendiente ||
      estado == EstadoViaje.contraoferta ||
      estado == EstadoViaje.aceptado;

  String get textoPrecio => precio == null ? "A convenir" : formatearPrecio(precio!);

  String get textoEstado {
    if (estado == EstadoViaje.pendiente) return "Buscando conductor";
    if (estado == EstadoViaje.contraoferta) return "Negociando precio";
    if (estado == EstadoViaje.aceptado) return "En curso";
    if (estado == EstadoViaje.finalizado) return "Completado";
    return "Cancelado";
  }

  Color get colorEstado {
    if (estado == EstadoViaje.pendiente) return Colors.orange;
    if (estado == EstadoViaje.contraoferta) return Colors.purple;
    if (estado == EstadoViaje.aceptado) return MyApp.azulPrincipal;
    if (estado == EstadoViaje.finalizado) return Colors.green;
    return Colors.red;
  }

  IconData get iconoEstado {
    if (estado == EstadoViaje.pendiente) return Icons.hourglass_top;
    if (estado == EstadoViaje.contraoferta) return Icons.swap_horiz;
    if (estado == EstadoViaje.aceptado) return Icons.two_wheeler;
    if (estado == EstadoViaje.finalizado) return Icons.check_circle;
    return Icons.cancel;
  }

  double? get kmRuta {
    final d = destinoPunto;
    if (d == null) return null;
    return kmViajeReal ?? Tarifas.kmPorCalle(origen, d);
  }

  double get _segundosLlegada {
    final inicio = motoInicio;
    if (inicio == null) return 0;
    final km = kmLlegadaReal ?? Tarifas.kmPorCalle(inicio, origen);
    return km / Tarifas.velocidadKmh * 3600 / Tarifas.aceleracionDemo;
  }

  double get _segundosViaje {
    final km = kmRuta;
    if (km == null) return 0;
    return km / Tarifas.velocidadKmh * 3600 / Tarifas.aceleracionDemo;
  }

  double get _segundosTranscurridos {
    final inicio = horaAceptado;
    if (inicio == null) return 0;
    return DateTime.now().difference(inicio).inMilliseconds / 1000.0;
  }

  FaseMoto get fase {
    final t = _segundosTranscurridos;
    final llegada = _segundosLlegada;
    if (t < llegada) return FaseMoto.alPasajero;
    if (destinoPunto != null && t < llegada + _segundosViaje) return FaseMoto.enViaje;
    return FaseMoto.terminado;
  }

  LatLng? get posicionMoto {
    final inicio = motoInicio;
    if (inicio == null || horaAceptado == null) return null;
    final t = _segundosTranscurridos;
    final llegada = _segundosLlegada;
    if (t < llegada) {
      final fraccion = llegada == 0 ? 1.0 : t / llegada;
      final rutaAlPasajero = rutaLlegada;
      if (rutaAlPasajero != null && rutaAlPasajero.length >= 2) {
        return puntoEnRuta(rutaAlPasajero, fraccion);
      }
      return mezclarPuntos(inicio, origen, fraccion);
    }
    final destino = destinoPunto;
    if (destino == null) return origen;
    final viaje = _segundosViaje;
    final avance = viaje == 0 ? 1.0 : ((t - llegada) / viaje).clamp(0.0, 1.0).toDouble();
    final rutaDelViaje = rutaViaje;
    if (rutaDelViaje != null && rutaDelViaje.length >= 2) {
      return puntoEnRuta(rutaDelViaje, avance);
    }
    return mezclarPuntos(origen, destino, avance);
  }

  double get progresoTotal {
    final total = _segundosLlegada + _segundosViaje;
    if (total <= 0) return 1;
    return (_segundosTranscurridos / total).clamp(0.0, 1.0).toDouble();
  }

  int get minutosRestantes {
    final t = _segundosTranscurridos;
    final llegada = _segundosLlegada;
    final f = fase;
    double restanteReal;
    if (f == FaseMoto.alPasajero) {
      restanteReal = llegada - t;
    } else if (f == FaseMoto.enViaje) {
      restanteReal = llegada + _segundosViaje - t;
    } else {
      return 0;
    }
    final simulados = restanteReal * Tarifas.aceleracionDemo;
    return math.max(1, (simulados / 60).ceil());
  }

  String textoProgreso({required bool paraPasajero}) {
    if (estado != EstadoViaje.aceptado) return "";
    final f = fase;
    if (f == FaseMoto.alPasajero) {
      return paraPasajero
          ? "El conductor llega en $minutosRestantes min"
          : "Llegas donde el pasajero en $minutosRestantes min";
    }
    if (f == FaseMoto.enViaje) {
      return "En viaje · faltan $minutosRestantes min";
    }
    if (destinoPunto != null) {
      return paraPasajero
          ? "Llegaste a tu destino"
          : "Llegaste al destino. Ya puedes finalizar el viaje.";
    }
    return paraPasajero
        ? "El conductor llegó a tu ubicación"
        : "Llegaste donde el pasajero";
  }
}

/// Reemplaza a la antigua ViajesLocal. Todo pasa por la colección 'viajes' de
/// Firestore: pasajero y conductor, en celulares distintos, ven los mismos
/// datos, casi en tiempo real (consultas automáticas cada pocos segundos).
class ViajesFirebase {
  ViajesFirebase._();

  static final CollectionReference<Map<String, dynamic>> _viajes =
      FirebaseFirestore.instance.collection('viajes');

  static Future<Viaje> crear({
    required UsuarioRegistrado pasajero,
    required String destino,
    required String metodoPago,
    required LatLng origen,
    LatLng? destinoPunto,
    int? precio,
  }) async {
    final viaje = Viaje(
      id: '',
      pasajeroUsuario: pasajero.usuario,
      pasajeroNombre: pasajero.nombre,
      destino: destino,
      metodoPago: metodoPago,
      origen: origen,
      destinoPunto: destinoPunto,
      precio: precio,
      fecha: DateTime.now(),
    );
    final ref = await _viajes.add(viaje.toMap());
    final doc = await ref.get();
    return Viaje.fromDoc(doc);
  }

  /// Ordena de más nueva a más antigua. Se hace aquí (y no con orderBy en la
  /// consulta) para que Firestore no exija índices compuestos.
  static List<Viaje> _ordenados(QuerySnapshot<Map<String, dynamic>> s) {
    final lista = s.docs.map(Viaje.fromDoc).toList();
    lista.sort((a, b) => b.fecha.compareTo(a.fecha));
    return lista;
  }

  static const GetOptions _delServidor = GetOptions(source: Source.server);

  /// Consulta al servidor cada cierto tiempo y emite el resultado.
  /// Reemplaza a .snapshots(): en web, la conexión abierta de Firestore se caía
  /// con un error interno (INTERNAL ASSERTION FAILED) y dejaba la app inestable,
  /// y por eso las solicitudes aparecían y desaparecían. Con consultas simples
  /// no hay conexión permanente que se pueda romper.
  /// Si una consulta falla, el error llega al stream y la siguiente lo corrige.
  static Stream<T> _sondear<T>(
    Future<T> Function() consulta, {
    Duration cada = const Duration(seconds: 3),
  }) {
    late final StreamController<T> ctrl;
    Timer? timer;
    var ocupado = false;
    var cerrado = false;

    Future<void> ejecutar() async {
      if (ocupado || cerrado) return;
      ocupado = true;
      try {
        final r = await consulta().timeout(const Duration(seconds: 10));
        if (!cerrado) ctrl.add(r);
      } catch (e) {
        if (!cerrado) ctrl.addError(e);
      } finally {
        ocupado = false;
      }
    }

    ctrl = StreamController<T>(
      onListen: () {
        ejecutar();
        timer = Timer.periodic(cada, (_) => ejecutar());
      },
      onCancel: () {
        cerrado = true;
        timer?.cancel();
      },
    );
    return ctrl.stream;
  }

  /// Solicitudes pendientes (pantalla del conductor).
  static Stream<List<Viaje>> pendientesStream() {
    return _sondear(() async {
      final s = await _viajes
          .where('estado', isEqualTo: EstadoViaje.pendiente.index)
          .get(_delServidor);
      return _ordenados(s);
    });
  }

  /// Viaje activo del pasajero (o null).
  static Stream<Viaje?> activoDePasajeroStream(String usuario) {
    return _sondear<Viaje?>(() async {
      final s = await _viajes
          .where('pasajeroUsuario', isEqualTo: usuario)
          .where('estado', whereIn: [
            EstadoViaje.pendiente.index,
            EstadoViaje.contraoferta.index,
            EstadoViaje.aceptado.index,
          ])
          .get(_delServidor);
      return s.docs.isEmpty ? null : Viaje.fromDoc(s.docs.first);
    }, cada: const Duration(seconds: 2));
  }

  /// Viaje activo del conductor (o null).
  static Stream<Viaje?> activoDeConductorStream(String usuario) {
    return _sondear<Viaje?>(() async {
      final s = await _viajes
          .where('conductorUsuario', isEqualTo: usuario)
          .where('estado', whereIn: [EstadoViaje.aceptado.index, EstadoViaje.contraoferta.index])
          .get(_delServidor);
      return s.docs.isEmpty ? null : Viaje.fromDoc(s.docs.first);
    }, cada: const Duration(seconds: 2));
  }

  /// Historial completo (todos los estados) de la persona.
  static Stream<List<Viaje>> historialDeStream(UsuarioRegistrado persona) {
    final campo = persona.rol == 'Pasajero' ? 'pasajeroUsuario' : 'conductorUsuario';
    return _sondear(() async {
      final s = await _viajes.where(campo, isEqualTo: persona.usuario).get(_delServidor);
      return _ordenados(s);
    }, cada: const Duration(seconds: 4));
  }

  /// Lee un viaje una sola vez (o null si no existe).
  static Future<Viaje?> leerViaje(String id) async {
    final d = await _viajes.doc(id).get(_delServidor);
    return d.exists ? Viaje.fromDoc(d) : null;
  }

  /// Sigue un viaje concreto (detalle y chat), consultándolo cada 2 segundos.
  static Stream<Viaje?> viajeStream(String id) {
    return _sondear<Viaje?>(() => leerViaje(id), cada: const Duration(seconds: 2));
  }

  static Future<void> _actualizar(String id, Map<String, dynamic> cambios) {
    return _viajes.doc(id).update(cambios);
  }

  static LatLng _puntoInicialMoto(LatLng origen, String id) {
    const desplazamientos = [
      [0.008, -0.007],
      [-0.007, -0.008],
      [0.006, 0.009],
      [-0.009, 0.006],
    ];
    final d = desplazamientos[id.hashCode.abs() % desplazamientos.length];
    return LatLng(origen.latitude + d[0], origen.longitude + d[1]);
  }

  static Future<void> _arrancar(Viaje viaje, String mensaje) {
    final motoInicio = _puntoInicialMoto(viaje.origen, viaje.id);
    return _actualizar(viaje.id, {
      'estado': EstadoViaje.aceptado.index,
      'contraoferta': null,
      'horaAceptado': Timestamp.now(),
      'motoInicio': GeoPoint(motoInicio.latitude, motoInicio.longitude),
      'mensajes': FieldValue.arrayUnion([
        {'emisor': 'sistema', 'texto': mensaje},
      ]),
    });
  }

  static Future<void> aceptar(Viaje viaje, UsuarioRegistrado conductor) async {
    await _actualizar(viaje.id, {
      'conductorUsuario': conductor.usuario,
      'conductorNombre': conductor.nombre,
      'placaConductor': conductor.placa,
      'modeloConductor': conductor.descripcionMoto,
    });
    await _arrancar(viaje, "Servicio aceptado. Puedes coordinar el punto exacto de encuentro.");
  }

  static Future<void> contraofertar(Viaje viaje, UsuarioRegistrado conductor, int monto) {
    return _actualizar(viaje.id, {
      'conductorUsuario': conductor.usuario,
      'conductorNombre': conductor.nombre,
      'placaConductor': conductor.placa,
      'modeloConductor': conductor.descripcionMoto,
      'estado': EstadoViaje.contraoferta.index,
      'contraoferta': monto,
      'mensajes': FieldValue.arrayUnion([
        {'emisor': 'sistema', 'texto': "${conductor.nombre} propone ${formatearPrecio(monto)} por el viaje."},
      ]),
    });
  }

  static Future<void> aceptarContraoferta(Viaje viaje) async {
    final monto = viaje.contraoferta;
    if (monto == null) return;
    await _actualizar(viaje.id, {'precio': monto});
    await _arrancar(
      viaje,
      "Contraoferta aceptada: ${formatearPrecio(monto)}. Puedes coordinar el punto exacto de encuentro.",
    );
  }

  static Future<void> _volverAPendiente(Viaje viaje, String mensaje) {
    return _actualizar(viaje.id, {
      'estado': EstadoViaje.pendiente.index,
      'contraoferta': null,
      'conductorUsuario': null,
      'conductorNombre': null,
      'placaConductor': null,
      'modeloConductor': null,
      'mensajes': FieldValue.arrayUnion([
        {'emisor': 'sistema', 'texto': mensaje},
      ]),
    });
  }

  static Future<void> rechazarContraoferta(Viaje viaje) {
    return _volverAPendiente(
      viaje,
      "El pasajero rechazó la contraoferta. La solicitud vuelve a estar disponible.",
    );
  }

  static Future<void> retirarContraoferta(Viaje viaje) {
    return _volverAPendiente(
      viaje,
      "El conductor retiró su contraoferta. La solicitud vuelve a estar disponible.",
    );
  }

  static Future<void> finalizar(Viaje viaje) {
    return _actualizar(viaje.id, {
      'estado': EstadoViaje.finalizado.index,
      'fechaFin': Timestamp.now(),
      'mensajes': FieldValue.arrayUnion([
        {'emisor': 'sistema', 'texto': "El viaje ha finalizado. ¡Gracias por usar Rapxi!"},
      ]),
    });
  }

  static Future<void> cancelar(Viaje viaje, String quien) {
    return _actualizar(viaje.id, {
      'estado': EstadoViaje.cancelado.index,
      'mensajes': FieldValue.arrayUnion([
        {'emisor': 'sistema', 'texto': "El viaje fue cancelado por el ${quien.toLowerCase()}."},
      ]),
    });
  }

  static Future<void> calificar(Viaje viaje, int estrellas) {
    return _actualizar(viaje.id, {'calificacion': estrellas});
  }

  /// Guarda la referencia del pago en línea antes de abrir el checkout de Wompi.
  static Future<void> iniciarPago(String viajeId, String referencia) {
    return _actualizar(viajeId, {
      'pagoReferencia': referencia,
      'pagoEstado': 'pendiente',
    });
  }

  /// Guarda cómo terminó el pago (pagado, pagado_manual, rechazado o pendiente).
  static Future<void> registrarPago(
    String viajeId, {
    required String estado,
    required String transaccion,
  }) {
    return _actualizar(viajeId, {
      'pagoEstado': estado,
      'pagoTransaccion': transaccion,
    });
  }

  static Future<void> agregarMensaje(Viaje viaje, String emisor, String texto) {
    return _actualizar(viaje.id, {
      'mensajes': FieldValue.arrayUnion([
        {'emisor': emisor, 'texto': texto},
      ]),
    });
  }
}

String formatearPrecio(int valor) {
  final s = valor.toString();
  final buffer = StringBuffer();
  for (int i = 0; i < s.length; i++) {
    final desdeElFinal = s.length - i;
    buffer.write(s[i]);
    if (desdeElFinal > 1 && desdeElFinal % 3 == 1) buffer.write('.');
  }
  return "\$${buffer.toString()}";
}

String formatearFecha(DateTime f) {
  const meses = ["Ene", "Feb", "Mar", "Abr", "May", "Jun", "Jul", "Ago", "Sep", "Oct", "Nov", "Dic"];
  final hora = f.hour.toString().padLeft(2, '0');
  final minuto = f.minute.toString().padLeft(2, '0');
  return "${f.day} ${meses[f.month - 1]} ${f.year} · $hora:$minuto";
}

class Estrellas extends StatelessWidget {
  final int valor;
  final double size;
  final ValueChanged<int>? onChanged;

  const Estrellas({super.key, required this.valor, this.size = 28, this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: List.generate(5, (i) {
        final icono = Icon(
          i < valor ? Icons.star_rounded : Icons.star_border_rounded,
          color: Colors.amber,
          size: size,
        );
        if (onChanged == null) return icono;
        return GestureDetector(
          onTap: () => onChanged!(i + 1),
          child: icono,
        );
      }),
    );
  }
}

void mostrarSnack(
  BuildContext context,
  String mensaje, {
  bool esError = false,
  Color? color,
}) {
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Text(mensaje, style: const TextStyle(fontWeight: FontWeight.bold)),
      backgroundColor: color ?? (esError ? Colors.redAccent : Colors.green),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 3),
    ),
  );
}

Future<int?> pedirMonto(
  BuildContext context, {
  required String titulo,
  String textoBoton = "Enviar",
  int? inicial,
}) {
  return showDialog<int>(
    context: context,
    builder: (ctx) => _DialogoMonto(titulo: titulo, textoBoton: textoBoton, inicial: inicial),
  );
}

class _DialogoMonto extends StatefulWidget {
  final String titulo;
  final String textoBoton;
  final int? inicial;

  const _DialogoMonto({required this.titulo, required this.textoBoton, this.inicial});

  @override
  State<_DialogoMonto> createState() => _DialogoMontoState();
}

class _DialogoMontoState extends State<_DialogoMonto> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.inicial?.toString() ?? "");
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _enviar() {
    final valor = int.tryParse(_controller.text.trim());
    if (valor == null || valor <= 0) {
      setState(() => _error = "Escribe un valor mayor que cero.");
      return;
    }
    Navigator.pop(context, valor);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.titulo),
      content: TextField(
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        onSubmitted: (_) => _enviar(),
        decoration: InputDecoration(
          prefixText: "\$ ",
          hintText: "Ej. 6000",
          errorText: _error,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text("Cancelar"),
        ),
        TextButton(
          onPressed: _enviar,
          child: Text(widget.textoBoton),
        ),
      ],
    );
  }
}

InputDecoration decoracionCampo({
  String? hint,
  IconData? icono,
  Widget? sufijo,
  double radio = 12,
  String? error, // mensaje rojo que sale justo debajo del campo
  String? ayuda, // texto gris de ayuda que sale justo debajo del campo
}) {
  return InputDecoration(
    hintText: hint,
    prefixIcon: icono != null ? Icon(icono, color: Colors.black54) : null,
    suffixIcon: sufijo,
    errorText: error,
    errorMaxLines: 3,
    errorStyle: const TextStyle(
      color: Colors.redAccent,
      fontSize: 12,
      fontWeight: FontWeight.w600,
    ),
    helperText: ayuda,
    helperMaxLines: 3,
    counterText: "",
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(radio),
      borderSide: const BorderSide(color: Colors.black26),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(radio),
      borderSide: const BorderSide(color: MyApp.azulPrincipal, width: 2),
    ),
    errorBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(radio),
      borderSide: const BorderSide(color: Colors.redAccent, width: 1.5),
    ),
    focusedErrorBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(radio),
      borderSide: const BorderSide(color: Colors.redAccent, width: 2),
    ),
  );
}

class CampoTexto extends StatelessWidget {
  final TextEditingController controller;
  final String etiqueta;
  final String hint;
  final IconData? icono;
  final TextInputType? teclado;
  final double radio;
  final String? error; // si no es null, se pinta en rojo debajo del campo
  final String? ayuda; // texto gris debajo del campo (cuando no hay error)
  final List<TextInputFormatter>? formatos;
  final int? maxLength;
  final ValueChanged<String>? onChanged;
  final TextCapitalization capitalizacion;

  const CampoTexto({
    super.key,
    required this.controller,
    required this.etiqueta,
    required this.hint,
    this.icono,
    this.teclado,
    this.radio = 12,
    this.error,
    this.ayuda,
    this.formatos,
    this.maxLength,
    this.onChanged,
    this.capitalizacion = TextCapitalization.none,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(etiqueta, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          keyboardType: teclado,
          inputFormatters: formatos,
          maxLength: maxLength,
          onChanged: onChanged,
          textCapitalization: capitalizacion,
          decoration: decoracionCampo(
            hint: hint,
            icono: icono,
            radio: radio,
            error: error,
            ayuda: ayuda,
          ),
        ),
      ],
    );
  }
}

class CampoPassword extends StatefulWidget {
  final TextEditingController controller;
  final String etiqueta;
  final String hint;
  final double radio;
  final String? error;
  final ValueChanged<String>? onChanged;

  const CampoPassword({
    super.key,
    required this.controller,
    this.etiqueta = "Contraseña *",
    this.hint = "Mínimo 8 caracteres",
    this.radio = 12,
    this.error,
    this.onChanged,
  });

  @override
  State<CampoPassword> createState() => _CampoPasswordState();
}

class _CampoPasswordState extends State<CampoPassword> {
  bool _ocultar = true;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.etiqueta, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        const SizedBox(height: 6),
        TextField(
          controller: widget.controller,
          obscureText: _ocultar,
          onChanged: widget.onChanged,
          decoration: decoracionCampo(
            hint: widget.hint,
            icono: Icons.lock_outline,
            radio: widget.radio,
            error: widget.error,
            sufijo: IconButton(
              icon: Icon(_ocultar ? Icons.visibility_outlined : Icons.visibility_off_outlined),
              onPressed: () => setState(() => _ocultar = !_ocultar),
            ),
          ),
        ),
      ],
    );
  }
}

/// Lista que se va marcando en verde mientras la persona escribe la contraseña,
/// para que vea qué le falta (mayúscula, minúscula, número y 8 caracteres).
class ReglasPassword extends StatelessWidget {
  final TextEditingController controller;

  const ReglasPassword({super.key, required this.controller});

  Widget _regla(String texto, bool cumple, bool vacia) {
    final Color color = vacia
        ? Colors.black45
        : (cumple ? Colors.green.shade700 : Colors.redAccent);
    final IconData icono = cumple
        ? Icons.check_circle
        : (vacia ? Icons.radio_button_unchecked : Icons.cancel);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          Icon(icono, size: 15, color: color),
          const SizedBox(width: 6),
          Expanded(child: Text(texto, style: TextStyle(fontSize: 12, color: color))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, valor, _) {
        final p = valor.text;
        final vacia = p.isEmpty;
        return Padding(
          padding: const EdgeInsets.only(top: 6, left: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _regla("Mínimo 8 caracteres", p.length >= 8, vacia),
              _regla("Una letra mayúscula (A-Z)", RegExp(r'[A-Z]').hasMatch(p), vacia),
              _regla("Una letra minúscula (a-z)", RegExp(r'[a-z]').hasMatch(p), vacia),
              _regla("Un número (0-9)", RegExp(r'\d').hasMatch(p), vacia),
            ],
          ),
        );
      },
    );
  }
}

/// Caja roja para errores que no pertenecen a un solo campo
/// (por ejemplo, "no hay internet" o "corrige los campos en rojo").
class CajaError extends StatelessWidget {
  final String texto;

  const CajaError(this.texto, {super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.red.shade50,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.red.shade200),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.error_outline, size: 20, color: Colors.redAccent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              texto,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: Colors.red.shade900,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Quita el "Exception: " que Dart le pone al inicio de los mensajes de error.
String mensajeLimpio(Object e) => e.toString().replaceFirst('Exception: ', '');

/// Todas las reglas de los formularios en un solo lugar.
/// Cada función devuelve el mensaje de error (en español) o null si está bien.
class Validar {
  Validar._();

  static String? nombre(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe tu nombre completo.";
    if (!RegExp(r"^[A-Za-zÁÉÍÓÚÜÑáéíóúüñ' ]+$").hasMatch(v)) {
      return "El nombre solo puede llevar letras y espacios (sin números ni símbolos).";
    }
    final palabras = v.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (palabras.length < 2) return "Escribe tu nombre y tu apellido.";
    if (palabras.any((p) => p.length < 2)) {
      return "Cada nombre o apellido debe tener al menos 2 letras.";
    }
    if (v.length > 60) return "El nombre es muy largo (máximo 60 caracteres).";
    return null;
  }

  static String? celular(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe tu número de celular.";
    if (!RegExp(r'^\d+$').hasMatch(v)) {
      return "El celular solo puede tener números (sin espacios, guiones ni +57).";
    }
    if (v.length != 10) {
      return "El celular debe tener exactamente 10 dígitos (ahora tiene ${v.length}).";
    }
    if (!v.startsWith('3')) {
      return "Un celular de Colombia empieza por 3. Ej. 3001234567";
    }
    return null;
  }

  static String? correo(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe tu correo electrónico.";
    final ok = RegExp(
      r'^[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}$',
    ).hasMatch(v);
    if (!ok) return "El correo no es válido. Debe verse así: nombre@gmail.com";
    return null;
  }

  static String? usuario(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe un nombre de usuario.";
    if (v.length < 3) return "El usuario debe tener al menos 3 caracteres.";
    if (v.length > 20) return "El usuario puede tener máximo 20 caracteres.";
    if (!RegExp(r'^[A-Za-z0-9._\-]+$').hasMatch(v)) {
      return "Usa solo letras, números, punto, guion o guion bajo (sin espacios, tildes ni ñ).";
    }
    return null;
  }

  static String? password(String p) {
    if (p.isEmpty) return "Escribe una contraseña.";
    if (p.contains(' ')) return "La contraseña no puede llevar espacios.";
    if (p.length < 8) {
      return "La contraseña debe tener al menos 8 caracteres (ahora tiene ${p.length}).";
    }
    if (!RegExp(r'[A-Z]').hasMatch(p)) return "A la contraseña le falta una letra mayúscula (A-Z).";
    if (!RegExp(r'[a-z]').hasMatch(p)) return "A la contraseña le falta una letra minúscula (a-z).";
    if (!RegExp(r'\d').hasMatch(p)) return "A la contraseña le falta al menos un número (0-9).";
    return null;
  }

  static String? confirmar(String p, String c) {
    if (c.isEmpty) return "Repite tu contraseña para confirmarla.";
    if (p != c) return "Las contraseñas no coinciden.";
    return null;
  }

  static String? documento(String t, {required bool esCedula}) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe tu número de documento.";
    if (esCedula) {
      if (!RegExp(r'^\d+$').hasMatch(v)) {
        return "La cédula solo puede tener números, sin puntos ni espacios.";
      }
      if (v.length < 6 || v.length > 10) {
        return "La cédula debe tener entre 6 y 10 dígitos (ahora tiene ${v.length}).";
      }
    } else {
      if (!RegExp(r'^[A-Za-z0-9]+$').hasMatch(v)) {
        return "El documento solo puede tener letras y números, sin espacios ni símbolos.";
      }
      if (v.length < 5 || v.length > 15) {
        return "El documento debe tener entre 5 y 15 caracteres.";
      }
    }
    return null;
  }

  /// Cédula del login: es opcional (los pasajeros la dejan vacía).
  static String? cedulaLogin(String t) {
    final v = t.trim();
    if (v.isEmpty) return null;
    if (!RegExp(r'^[A-Za-z0-9]{5,15}$').hasMatch(v)) {
      return "La cédula debe tener entre 5 y 15 letras o números, sin puntos ni espacios. Si eres pasajero, déjala vacía.";
    }
    return null;
  }

  static String? placa(String t) {
    final v = t.toUpperCase().replaceAll(RegExp(r'[\s\-]'), '');
    if (v.isEmpty) return "Escribe la placa de tu moto.";
    if (!RegExp(r'^[A-Z]{3}\d{2}[A-Z]?$').hasMatch(v)) {
      return "La placa no es válida: 3 letras, 2 números y 1 letra opcional. Ej. ABC12D";
    }
    return null;
  }

  static String? marca(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe la marca de tu moto. Ej. Bajaj";
    if (v.length < 2) return "La marca debe tener al menos 2 caracteres.";
    if (v.length > 30) return "La marca es muy larga (máximo 30 caracteres).";
    return null;
  }

  static String? modelo(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe el modelo de tu moto. Ej. Boxer CT 100";
    if (v.length < 2) return "El modelo debe tener al menos 2 caracteres.";
    if (v.length > 30) return "El modelo es muy largo (máximo 30 caracteres).";
    return null;
  }

  static String? color(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe el color de tu moto. Ej. Rojo";
    if (!RegExp(r'^[A-Za-zÁÉÍÓÚÜÑáéíóúüñ ]{3,20}$').hasMatch(v)) {
      return "El color solo puede llevar letras (entre 3 y 20). Ej. Rojo";
    }
    return null;
  }

  static String? licencia(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe el número de tu licencia de conducción.";
    if (!RegExp(r'^[A-Za-z0-9]{5,20}$').hasMatch(v)) {
      return "La licencia debe tener entre 5 y 20 letras o números, sin espacios ni símbolos.";
    }
    return null;
  }

  static String? soat(String t) {
    final v = t.trim();
    if (v.isEmpty) return "Escribe el número de póliza de tu SOAT.";
    if (!RegExp(r'^[A-Za-z0-9\-]{5,25}$').hasMatch(v)) {
      return "La póliza debe tener entre 5 y 25 letras, números o guiones, sin espacios.";
    }
    return null;
  }

  static String? fecha(DateTime? d, String de) {
    if (d == null) return "Elige la fecha de vencimiento de $de.";
    return null;
  }
}

/// Resultado de intentar iniciar sesión: o entra la persona, o viene el mensaje
/// y el campo donde hay que mostrarlo ('usuario', 'cedula', 'password' o 'general').
class ResultadoLogin {
  final UsuarioRegistrado? usuario;
  final String? campo;
  final String? mensaje;

  const ResultadoLogin.ok(UsuarioRegistrado u)
      : usuario = u,
        campo = null,
        mensaje = null;

  const ResultadoLogin.error(this.campo, this.mensaje) : usuario = null;
}

// ----------------------------------------------------
// 1. PORTADA
// ----------------------------------------------------
class Portada extends StatelessWidget {
  const Portada({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              MyApp.azulPrincipal,
              MyApp.azulOscuro,
            ],
          ),
        ),
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 24.0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 450),
                  child: TweenAnimationBuilder<double>(
                    tween: Tween<double>(begin: 0, end: 1),
                    duration: const Duration(milliseconds: 900),
                    curve: Curves.easeOutCubic,
                    builder: (context, valor, hijo) {
                      return Opacity(
                        opacity: valor,
                        child: Transform.translate(
                          offset: Offset(0, 30 * (1 - valor)),
                          child: hijo,
                        ),
                      );
                    },
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(20),
                          decoration: const BoxDecoration(
                            color: Color(0x1FFFFFFF),
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black26,
                                blurRadius: 20,
                                offset: Offset(0, 10),
                              )
                            ],
                          ),
                          child: const Icon(
                            Icons.two_wheeler_rounded,
                            size: 80,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          "RAPXI",
                          style: TextStyle(
                            fontSize: 48,
                            fontWeight: FontWeight.w900,
                            color: Colors.white,
                            letterSpacing: 3.0,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                          decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: const Text(
                            "Tu camino, nuestra ruta",
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(height: 32),
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: const Color(0x26FFFFFF),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: Colors.white24),
                          ),
                          child: const Row(
                            mainAxisAlignment: MainAxisAlignment.spaceAround,
                            children: [
                              _FeatureItem(icon: Icons.flash_on, label: "Rápido"),
                              _FeatureItem(icon: Icons.shield, label: "Seguro"),
                              _FeatureItem(icon: Icons.attach_money, label: "Económico"),
                            ],
                          ),
                        ),
                        const SizedBox(height: 32),
                        // BOTÓN ÚNICO DE INICIO DE SESIÓN (pasajero y conductor)
                        SizedBox(
                          width: double.infinity,
                          height: 56,
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.black,
                              foregroundColor: Colors.white,
                              elevation: 4,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(30),
                              ),
                            ),
                            onPressed: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(builder: (context) => const PantallaLogin()),
                              );
                            },
                            child: const Text(
                              "Iniciar sesión",
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                            ),
                          ),
                        ),
                        const SizedBox(height: 24),
                        const Text(
                          "Hecho en Quibdó, Chocó 💙",
                          style: TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FeatureItem extends StatelessWidget {
  final IconData icon;
  final String label;

  const _FeatureItem({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Icon(icon, color: Colors.white, size: 24),
        const SizedBox(height: 4),
        Text(
          label,
          style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

// ----------------------------------------------------
// 2. PANTALLA DE LOGIN ÚNICA
//    - Pasajero: solo nombre de usuario y contraseña (la cédula es OPCIONAL: la deja vacía).
//    - Conductor: además escribe su cédula.
//    - Los errores salen en rojo justo debajo del campo que falló.
// ----------------------------------------------------
class PantallaLogin extends StatefulWidget {
  const PantallaLogin({super.key});

  @override
  State<PantallaLogin> createState() => _PantallaLoginState();
}

class _PantallaLoginState extends State<PantallaLogin> {
  final TextEditingController _usuarioController = TextEditingController();
  final TextEditingController _cedulaController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  bool _cargando = false;

  String? _errorUsuario;
  String? _errorCedula;
  String? _errorPassword;
  String? _errorGeneral;

  @override
  void dispose() {
    _usuarioController.dispose();
    _cedulaController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _iniciarSesion() async {
    final usuario = _usuarioController.text.trim();
    final cedula = _cedulaController.text.trim();
    final password = _passwordController.text;

    final errUsuario = usuario.isEmpty ? "Escribe tu nombre de usuario." : null;
    final errCedula = Validar.cedulaLogin(cedula);
    final errPassword = password.isEmpty ? "Escribe tu contraseña." : null;

    setState(() {
      _errorUsuario = errUsuario;
      _errorCedula = errCedula;
      _errorPassword = errPassword;
      _errorGeneral = null;
    });
    if (errUsuario != null || errCedula != null || errPassword != null) return;

    // Si escribió cédula entra como Conductor; si la deja vacía, como Pasajero.
    final esConductor = cedula.isNotEmpty;
    final rol = esConductor ? "Conductor" : "Pasajero";

    setState(() => _cargando = true);
    var resultado = await AuthFirebase.iniciarSesionDetallado(
      usuario: usuario,
      password: password,
      rol: rol,
    );
    if (!mounted) return;

    // El conductor debe escribir la cédula con la que se registró.
    final entro = resultado.usuario;
    if (entro != null && esConductor && (entro.cedula ?? "").trim() != cedula) {
      await AuthFirebase.cerrarSesion();
      if (!mounted) return;
      resultado = const ResultadoLogin.error(
        'cedula',
        'La cédula no coincide con la que registró ese conductor. Revísala.',
      );
    }

    final encontrado = resultado.usuario;
    if (encontrado == null) {
      setState(() {
        _cargando = false;
        switch (resultado.campo) {
          case 'usuario':
            _errorUsuario = resultado.mensaje;
            break;
          case 'cedula':
            _errorCedula = resultado.mensaje;
            break;
          case 'password':
            _errorPassword = resultado.mensaje;
            break;
          default:
            _errorGeneral = resultado.mensaje;
        }
      });
      return;
    }

    setState(() => _cargando = false);

    mostrarSnack(
      context,
      "¡Bienvenido/a de nuevo, ${encontrado.nombre}! Has iniciado sesión como ${encontrado.rol}.",
    );

    final Widget destino = pantallaPorRol(encontrado);

    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => destino),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: MyApp.azulPrincipal,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 16.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 450),
                child: Container(
                  padding: const EdgeInsets.all(32.0),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black26,
                        blurRadius: 15,
                        offset: Offset(0, 5),
                      )
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      const Text(
                        "Iniciar Sesión",
                        style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: Colors.black87),
                      ),
                      const SizedBox(height: 30),
                      CampoTexto(
                        controller: _usuarioController,
                        etiqueta: "Nombre de usuario",
                        hint: "Escribe tu nombre de usuario",
                        icono: Icons.person_outline,
                        radio: 25,
                        error: _errorUsuario,
                        onChanged: (_) {
                          if (_errorUsuario != null) setState(() => _errorUsuario = null);
                        },
                      ),
                      const SizedBox(height: 20),
                      CampoTexto(
                        controller: _cedulaController,
                        etiqueta: "Cédula (opcional)",
                        hint: "Solo si eres conductor",
                        ayuda: "Pasajeros: dejen este campo vacío, no es necesario.",
                        icono: Icons.badge_outlined,
                        teclado: TextInputType.text,
                        radio: 25,
                        maxLength: 15,
                        formatos: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9]'))],
                        error: _errorCedula,
                        onChanged: (_) {
                          if (_errorCedula != null) setState(() => _errorCedula = null);
                        },
                      ),
                      const SizedBox(height: 20),
                      CampoPassword(
                        controller: _passwordController,
                        etiqueta: "Contraseña",
                        hint: "Escribe tu contraseña",
                        radio: 25,
                        error: _errorPassword,
                        onChanged: (_) {
                          if (_errorPassword != null) setState(() => _errorPassword = null);
                        },
                      ),
                      if (_errorGeneral != null) ...[
                        const SizedBox(height: 20),
                        CajaError(_errorGeneral!),
                      ],
                      const SizedBox(height: 30),
                      SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: MyApp.azulPrincipal,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                          ),
                          onPressed: _cargando ? null : _iniciarSesion,
                          child: _cargando
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    color: Colors.white,
                                    strokeWidth: 2.5,
                                  ),
                                )
                              : const Text(
                                  "Iniciar sesión",
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        children: [
                          TextButton(
                            onPressed: () {
                              mostrarSnack(
                                context,
                                "Próximamente: recuperación de contraseña.",
                                color: Colors.blueGrey,
                              );
                            },
                            child: const Text(
                              "Olvidé mi contraseña",
                              style: TextStyle(color: Colors.black54, fontSize: 13),
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(builder: (context) => const ElegirRolRegistro()),
                              );
                            },
                            child: const Text(
                              "Regístrate",
                              style: TextStyle(
                                color: MyApp.azulPrincipal,
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 3. ELEGIR ROL PARA REGISTRARSE
// (el login es único, pero al crear la cuenta sí hay que saber el rol
// porque piden datos distintos)
// ----------------------------------------------------
class ElegirRolRegistro extends StatelessWidget {
  const ElegirRolRegistro({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: MyApp.azulPrincipal,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 16.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 450),
                child: Container(
                  padding: const EdgeInsets.all(28.0),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black26,
                        blurRadius: 15,
                        offset: Offset(0, 5),
                      )
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      const Text(
                        "Regístrate",
                        style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: Colors.black87),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        "¿Cómo vas a usar Rapxi?",
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: MyApp.azulPrincipal,
                        ),
                      ),
                      const SizedBox(height: 24),
                      _OpcionRol(
                        icono: Icons.person_outline,
                        titulo: "Como pasajero",
                        descripcion: "Solicitar viaje",
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(builder: (context) => const RegistroPasajero()),
                          );
                        },
                      ),
                      const SizedBox(height: 14),
                      _OpcionRol(
                        icono: Icons.two_wheeler_outlined,
                        titulo: "Como conductor",
                        descripcion: "Aceptar viaje",
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(builder: (context) => const RegistroConductor()),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OpcionRol extends StatelessWidget {
  final IconData icono;
  final String titulo;
  final String descripcion;
  final VoidCallback onTap;

  const _OpcionRol({
    required this.icono,
    required this.titulo,
    required this.descripcion,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0x140C56C8),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: const BoxDecoration(
                  color: MyApp.azulPrincipal,
                  shape: BoxShape.circle,
                ),
                child: Icon(icono, color: Colors.white, size: 28),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      titulo,
                      style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      descripcion,
                      style: const TextStyle(fontSize: 13, color: Colors.black54),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.arrow_forward_ios, size: 16, color: Colors.black38),
            ],
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 4. REGISTRO CONDUCTOR (en 4 pasos)
// ----------------------------------------------------
String _fechaISO(DateTime d) =>
    "${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}";

String _fechaLegible(DateTime d) =>
    "${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}";

bool _correoValido(String correo) => RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(correo);

/// Abre el calendario para elegir la fecha de vencimiento (no permite fechas pasadas).
Future<DateTime?> _elegirFechaVencimiento(BuildContext context, DateTime? actual) {
  final hoy = DateTime.now();
  final desde = DateTime(hoy.year, hoy.month, hoy.day);
  return showDatePicker(
    context: context,
    initialDate: actual ?? desde.add(const Duration(days: 180)),
    firstDate: desde,
    lastDate: DateTime(hoy.year + 15, 12, 31),
    helpText: "Fecha de vencimiento",
  );
}

class _CampoFecha extends StatelessWidget {
  final String etiqueta;
  final DateTime? valor;
  final VoidCallback onTap;
  final String? error;

  const _CampoFecha({
    required this.etiqueta,
    required this.valor,
    required this.onTap,
    this.error,
  });

  @override
  Widget build(BuildContext context) {
    final v = valor;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(etiqueta, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        const SizedBox(height: 6),
        InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: InputDecorator(
            decoration: decoracionCampo(icono: Icons.event_outlined, error: error),
            child: Text(
              v == null ? "Toca para elegir la fecha" : _fechaLegible(v),
              style: TextStyle(
                fontSize: 16,
                color: v == null ? Colors.black38 : Colors.black87,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SelectorDocumento extends StatelessWidget {
  static const List<String> tipos = [
    "Cédula de ciudadanía",
    "Cédula de extranjería",
    "PPT u otro documento",
  ];

  final String valor;
  final ValueChanged<String> onChanged;

  const _SelectorDocumento({required this.valor, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          "Tipo de documento *",
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: tipos.map((t) {
            final elegido = valor == t;
            return ChoiceChip(
              label: Text(t),
              selected: elegido,
              selectedColor: MyApp.azulPrincipal,
              checkmarkColor: Colors.white,
              labelStyle: TextStyle(
                color: elegido ? Colors.white : Colors.black87,
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
              onSelected: (_) => onChanged(t),
            );
          }).toList(),
        ),
      ],
    );
  }
}

class _InfoRegistro extends StatelessWidget {
  final String texto;

  const _InfoRegistro(this.texto);

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0x140C56C8),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.info_outline, size: 18, color: MyApp.azulPrincipal),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              texto,
              style: const TextStyle(fontSize: 12.5, color: Colors.black87),
            ),
          ),
        ],
      ),
    );
  }
}

class RegistroConductor extends StatefulWidget {
  const RegistroConductor({super.key});

  @override
  State<RegistroConductor> createState() => _RegistroConductorState();
}

class _RegistroConductorState extends State<RegistroConductor> {
  static const List<String> _titulos = [
    "Datos personales",
    "Tu moto",
    "Documentos",
    "Crea tu acceso",
  ];

  int _paso = 0;
  bool _cargando = false;

  // Los errores solo se muestran después de tocar "Siguiente" / "Enviar".
  // Una vez visibles, se actualizan mientras la persona corrige.
  bool _verErrores = false;
  String? _errorUsuarioServidor;
  String? _errorDocumentoServidor;
  String? _errorGeneral;

  String _tipoDocumento = _SelectorDocumento.tipos.first;
  DateTime? _licenciaVence;
  DateTime? _soatVence;

  // Paso 1: datos personales
  final TextEditingController _nombreCtrl = TextEditingController();
  final TextEditingController _documentoCtrl = TextEditingController();
  final TextEditingController _telefonoCtrl = TextEditingController();
  final TextEditingController _correoCtrl = TextEditingController();
  // Paso 2: moto
  final TextEditingController _placaCtrl = TextEditingController();
  final TextEditingController _marcaCtrl = TextEditingController();
  final TextEditingController _modeloCtrl = TextEditingController();
  final TextEditingController _colorCtrl = TextEditingController();
  // Paso 3: documentos
  final TextEditingController _licenciaCtrl = TextEditingController();
  final TextEditingController _soatCtrl = TextEditingController();
  // Paso 4: acceso
  final TextEditingController _usuarioCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _confirmarCtrl = TextEditingController();

  @override
  void dispose() {
    _nombreCtrl.dispose();
    _documentoCtrl.dispose();
    _telefonoCtrl.dispose();
    _correoCtrl.dispose();
    _placaCtrl.dispose();
    _marcaCtrl.dispose();
    _modeloCtrl.dispose();
    _colorCtrl.dispose();
    _licenciaCtrl.dispose();
    _soatCtrl.dispose();
    _usuarioCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmarCtrl.dispose();
    super.dispose();
  }

  bool get _esCedula => _tipoDocumento == _SelectorDocumento.tipos.first;

  /// La placa se guarda en mayúsculas y sin guiones ni espacios (ej. ABC12D).
  String _placaLimpia() =>
      _placaCtrl.text.toUpperCase().replaceAll(RegExp(r'[\s\-]'), '');

  /// Errores de cada campo del paso (null = ese campo está bien).
  List<String?> _erroresDelPaso(int paso) {
    switch (paso) {
      case 0:
        return [
          Validar.nombre(_nombreCtrl.text),
          Validar.documento(_documentoCtrl.text, esCedula: _esCedula),
          Validar.celular(_telefonoCtrl.text),
          Validar.correo(_correoCtrl.text),
        ];
      case 1:
        return [
          Validar.placa(_placaCtrl.text),
          Validar.marca(_marcaCtrl.text),
          Validar.modelo(_modeloCtrl.text),
          Validar.color(_colorCtrl.text),
        ];
      case 2:
        return [
          Validar.licencia(_licenciaCtrl.text),
          Validar.fecha(_licenciaVence, "tu licencia"),
          Validar.soat(_soatCtrl.text),
          Validar.fecha(_soatVence, "tu SOAT"),
        ];
      default:
        return [
          Validar.usuario(_usuarioCtrl.text),
          Validar.password(_passwordCtrl.text),
          Validar.confirmar(_passwordCtrl.text, _confirmarCtrl.text),
        ];
    }
  }

  bool _pasoValido(int paso) => _erroresDelPaso(paso).every((e) => e == null);

  /// Devuelve el error solo si ya se intentó avanzar.
  String? _ver(String? Function() validar) => _verErrores ? validar() : null;

  void _refrescar(String _) => setState(() {});

  void _atras() {
    if (_paso > 0) {
      setState(() {
        _paso--;
        _verErrores = false;
        _errorGeneral = null;
      });
    } else {
      Navigator.pop(context);
    }
  }

  void _siguiente() {
    setState(() {
      _verErrores = true;
      _errorGeneral = null;
    });
    if (!_pasoValido(_paso)) return; // los errores salen debajo de cada campo

    if (_paso < _titulos.length - 1) {
      setState(() {
        _paso++;
        _verErrores = false;
      });
    } else {
      _enviar();
    }
  }

  Future<void> _elegirLicencia() async {
    final f = await _elegirFechaVencimiento(context, _licenciaVence);
    if (f != null && mounted) setState(() => _licenciaVence = f);
  }

  Future<void> _elegirSoat() async {
    final f = await _elegirFechaVencimiento(context, _soatVence);
    if (f != null && mounted) setState(() => _soatVence = f);
  }

  Future<void> _enviar() async {
    // Revisamos todos los pasos otra vez por seguridad.
    for (var p = 0; p < _titulos.length; p++) {
      if (!_pasoValido(p)) {
        setState(() {
          _paso = p;
          _verErrores = true;
        });
        return;
      }
    }

    final usuario = _usuarioCtrl.text.trim().toLowerCase();
    final documento = _documentoCtrl.text.trim();

    setState(() {
      _cargando = true;
      _errorUsuarioServidor = null;
      _errorDocumentoServidor = null;
      _errorGeneral = null;
    });

    if (await AuthFirebase.cedulaRegistrada(documento)) {
      if (!mounted) return;
      setState(() {
        _cargando = false;
        _paso = 0;
        _verErrores = true;
        _errorDocumentoServidor =
            "Ese documento ya está registrado. Si ya tienes cuenta, inicia sesión.";
      });
      return;
    }

    if (await AuthFirebase.usuarioExiste(usuario, "Conductor")) {
      if (!mounted) return;
      setState(() {
        _cargando = false;
        _paso = 3;
        _verErrores = true;
        _errorUsuarioServidor = "Ese usuario ya está en uso. Elige otro.";
      });
      return;
    }

    try {
      await AuthFirebase.registrar(
        rol: "Conductor",
        nombre: _nombreCtrl.text.trim(),
        usuario: usuario,
        password: _passwordCtrl.text,
        cedula: documento,
        tipoDocumento: _tipoDocumento,
        telefono: _telefonoCtrl.text.trim(),
        correo: _correoCtrl.text.trim().toLowerCase(),
        placa: _placaLimpia(),
        marca: _marcaCtrl.text.trim(),
        modelo: _modeloCtrl.text.trim(),
        color: _colorCtrl.text.trim(),
        licenciaNumero: _licenciaCtrl.text.trim().toUpperCase(),
        licenciaVence: _fechaISO(_licenciaVence!),
        soatNumero: _soatCtrl.text.trim().toUpperCase(),
        soatVence: _fechaISO(_soatVence!),
        estado: "pendiente",
      );
    } catch (e) {
      if (!mounted) return;
      final msg = mensajeLimpio(e);
      setState(() {
        _cargando = false;
        if (msg.contains('ya está en uso')) {
          _paso = 3;
          _verErrores = true;
          _errorUsuarioServidor = "Ese usuario ya está en uso. Elige otro.";
        } else {
          _errorGeneral = "No se pudo completar el registro: $msg";
        }
      });
      return;
    }

    if (!mounted) return;
    setState(() => _cargando = false);
    mostrarSnack(
      context,
      "¡Registro enviado! Tu cuenta quedó pendiente de revisión. Podrás recibir viajes cuando la aprobemos.",
    );
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const PantallaLogin()),
      (route) => route.isFirst,
    );
  }

  List<Widget> _contenidoPaso() {
    if (_paso == 0) {
      return [
        CampoTexto(
          controller: _nombreCtrl,
          etiqueta: "Nombre completo *",
          hint: "Ej. Juan Pérez Mosquera",
          icono: Icons.person_outline,
          maxLength: 60,
          capitalizacion: TextCapitalization.words,
          onChanged: _refrescar,
          error: _ver(() => Validar.nombre(_nombreCtrl.text)),
        ),
        const SizedBox(height: 14),
        _SelectorDocumento(
          valor: _tipoDocumento,
          onChanged: (v) => setState(() {
            _tipoDocumento = v;
            _documentoCtrl.clear();
            _errorDocumentoServidor = null;
          }),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _documentoCtrl,
          etiqueta: "Número de documento *",
          hint: _esCedula ? "Ej. 1077000000" : "Ej. A1234567",
          icono: Icons.badge_outlined,
          teclado: _esCedula ? TextInputType.number : TextInputType.text,
          maxLength: _esCedula ? 10 : 15,
          formatos: [
            _esCedula
                ? FilteringTextInputFormatter.digitsOnly
                : FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9]')),
          ],
          onChanged: (_) => setState(() => _errorDocumentoServidor = null),
          error: _errorDocumentoServidor ??
              _ver(() => Validar.documento(_documentoCtrl.text, esCedula: _esCedula)),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _telefonoCtrl,
          etiqueta: "Celular *",
          hint: "Ej. 3001234567",
          icono: Icons.phone_outlined,
          teclado: TextInputType.phone,
          maxLength: 10,
          formatos: [FilteringTextInputFormatter.digitsOnly],
          onChanged: _refrescar,
          error: _ver(() => Validar.celular(_telefonoCtrl.text)),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _correoCtrl,
          etiqueta: "Correo electrónico *",
          hint: "Ej. juanperez@gmail.com",
          icono: Icons.mail_outline,
          teclado: TextInputType.emailAddress,
          formatos: [FilteringTextInputFormatter.deny(RegExp(r'\s'))],
          onChanged: _refrescar,
          error: _ver(() => Validar.correo(_correoCtrl.text)),
        ),
      ];
    }

    if (_paso == 1) {
      return [
        CampoTexto(
          controller: _placaCtrl,
          etiqueta: "Placa de la moto *",
          hint: "Ej. ABC12D",
          icono: Icons.pin_outlined,
          maxLength: 8,
          capitalizacion: TextCapitalization.characters,
          formatos: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9\- ]'))],
          onChanged: _refrescar,
          error: _ver(() => Validar.placa(_placaCtrl.text)),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _marcaCtrl,
          etiqueta: "Marca *",
          hint: "Ej. Bajaj, AKT, Yamaha",
          icono: Icons.two_wheeler_outlined,
          maxLength: 30,
          capitalizacion: TextCapitalization.words,
          onChanged: _refrescar,
          error: _ver(() => Validar.marca(_marcaCtrl.text)),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _modeloCtrl,
          etiqueta: "Modelo *",
          hint: "Ej. Boxer CT 100",
          icono: Icons.motorcycle_outlined,
          maxLength: 30,
          capitalizacion: TextCapitalization.words,
          onChanged: _refrescar,
          error: _ver(() => Validar.modelo(_modeloCtrl.text)),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _colorCtrl,
          etiqueta: "Color *",
          hint: "Ej. Rojo",
          icono: Icons.palette_outlined,
          maxLength: 20,
          capitalizacion: TextCapitalization.words,
          onChanged: _refrescar,
          error: _ver(() => Validar.color(_colorCtrl.text)),
        ),
      ];
    }

    if (_paso == 2) {
      return [
        const _InfoRegistro(
          "Estos datos los revisamos antes de aprobar tu cuenta. Debes tener la licencia y el SOAT vigentes.",
        ),
        const SizedBox(height: 16),
        CampoTexto(
          controller: _licenciaCtrl,
          etiqueta: "Número de licencia de conducción *",
          hint: "Ej. 1077000000",
          icono: Icons.credit_card_outlined,
          maxLength: 20,
          formatos: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9]'))],
          onChanged: _refrescar,
          error: _ver(() => Validar.licencia(_licenciaCtrl.text)),
        ),
        const SizedBox(height: 14),
        _CampoFecha(
          etiqueta: "Vencimiento de la licencia *",
          valor: _licenciaVence,
          onTap: _elegirLicencia,
          error: _ver(() => Validar.fecha(_licenciaVence, "tu licencia")),
        ),
        const SizedBox(height: 14),
        CampoTexto(
          controller: _soatCtrl,
          etiqueta: "Número de póliza del SOAT *",
          hint: "Ej. 12345678",
          icono: Icons.verified_user_outlined,
          maxLength: 25,
          formatos: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9\-]'))],
          onChanged: _refrescar,
          error: _ver(() => Validar.soat(_soatCtrl.text)),
        ),
        const SizedBox(height: 14),
        _CampoFecha(
          etiqueta: "Vencimiento del SOAT *",
          valor: _soatVence,
          onTap: _elegirSoat,
          error: _ver(() => Validar.fecha(_soatVence, "tu SOAT")),
        ),
      ];
    }

    return [
      const _InfoRegistro(
        "Para entrar a la app escribirás tu usuario, tu cédula y tu contraseña.",
      ),
      const SizedBox(height: 16),
      CampoTexto(
        controller: _usuarioCtrl,
        etiqueta: "Usuario *",
        hint: "Ej. juanperez",
        ayuda: "De 3 a 20 caracteres: letras, números, punto, guion o guion bajo.",
        icono: Icons.person_outline,
        maxLength: 20,
        formatos: [FilteringTextInputFormatter.deny(RegExp(r'\s'))],
        onChanged: (_) => setState(() => _errorUsuarioServidor = null),
        error: _errorUsuarioServidor ?? _ver(() => Validar.usuario(_usuarioCtrl.text)),
      ),
      const SizedBox(height: 14),
      CampoPassword(
        controller: _passwordCtrl,
        hint: "Mínimo 8 caracteres",
        onChanged: _refrescar,
        error: _ver(() => Validar.password(_passwordCtrl.text)),
      ),
      ReglasPassword(controller: _passwordCtrl),
      const SizedBox(height: 14),
      CampoPassword(
        controller: _confirmarCtrl,
        etiqueta: "Confirmar contraseña *",
        hint: "Repite tu contraseña",
        onChanged: _refrescar,
        error: _ver(() => Validar.confirmar(_passwordCtrl.text, _confirmarCtrl.text)),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final esUltimo = _paso == _titulos.length - 1;
    final hayErroresVisibles = _verErrores && !_pasoValido(_paso);

    return Scaffold(
      backgroundColor: MyApp.azulPrincipal,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: _cargando ? null : _atras,
        ),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 500),
                child: Container(
                  padding: const EdgeInsets.all(28.0),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(24)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        "Registro de Conductor",
                        style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        "Completa tus datos para mayor seguridad en Quibdó",
                        style: TextStyle(color: Colors.grey, fontSize: 13),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        "Paso ${_paso + 1} de ${_titulos.length} · ${_titulos[_paso]}",
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: MyApp.azulPrincipal,
                        ),
                      ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: LinearProgressIndicator(
                          value: (_paso + 1) / _titulos.length,
                          minHeight: 8,
                          backgroundColor: Colors.black12,
                          color: MyApp.azulPrincipal,
                        ),
                      ),
                      const SizedBox(height: 20),
                      ..._contenidoPaso(),
                      if (_errorGeneral != null) ...[
                        const SizedBox(height: 16),
                        CajaError(_errorGeneral!),
                      ],
                      if (hayErroresVisibles) ...[
                        const SizedBox(height: 16),
                        const CajaError("Corrige los campos marcados en rojo para continuar."),
                      ],
                      const SizedBox(height: 24),
                      Row(
                        children: [
                          if (_paso > 0) ...[
                            Expanded(
                              child: SizedBox(
                                height: 50,
                                child: OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    side: const BorderSide(color: Colors.black26),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                                  ),
                                  onPressed: _cargando ? null : _atras,
                                  child: const Text(
                                    "Atrás",
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.black87,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                          ],
                          Expanded(
                            child: SizedBox(
                              height: 50,
                              child: ElevatedButton(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: MyApp.azulPrincipal,
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                                ),
                                onPressed: _cargando ? null : _siguiente,
                                child: _cargando
                                    ? const SizedBox(
                                        width: 22,
                                        height: 22,
                                        child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                                      )
                                    : Text(
                                        esUltimo ? "Enviar registro" : "Siguiente",
                                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                      ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 5. REGISTRO PASAJERO
// ----------------------------------------------------
class RegistroPasajero extends StatefulWidget {
  const RegistroPasajero({super.key});

  @override
  State<RegistroPasajero> createState() => _RegistroPasajeroState();
}

class _RegistroPasajeroState extends State<RegistroPasajero> {
  final TextEditingController _nombreCtrl = TextEditingController();
  final TextEditingController _telefonoCtrl = TextEditingController();
  final TextEditingController _correoCtrl = TextEditingController();
  final TextEditingController _usuarioCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _confirmarCtrl = TextEditingController();

  bool _cargando = false;

  // Los errores solo se muestran después de tocar "Registrarme".
  // Una vez visibles, se actualizan mientras la persona corrige.
  bool _verErrores = false;
  String? _errorUsuarioServidor;
  String? _errorGeneral;

  @override
  void dispose() {
    _nombreCtrl.dispose();
    _telefonoCtrl.dispose();
    _correoCtrl.dispose();
    _usuarioCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmarCtrl.dispose();
    super.dispose();
  }

  List<String?> _errores() => [
        Validar.nombre(_nombreCtrl.text),
        Validar.celular(_telefonoCtrl.text),
        Validar.correo(_correoCtrl.text),
        Validar.usuario(_usuarioCtrl.text),
        Validar.password(_passwordCtrl.text),
        Validar.confirmar(_passwordCtrl.text, _confirmarCtrl.text),
      ];

  bool get _todoValido => _errores().every((e) => e == null);

  /// Devuelve el error solo si ya se intentó registrar.
  String? _ver(String? Function() validar) => _verErrores ? validar() : null;

  void _refrescar(String _) => setState(() {});

  Future<void> _validar() async {
    setState(() {
      _verErrores = true;
      _errorGeneral = null;
    });
    if (!_todoValido) return; // los errores salen debajo de cada campo

    final nombre = _nombreCtrl.text.trim();
    final telefono = _telefonoCtrl.text.trim();
    final correo = _correoCtrl.text.trim().toLowerCase();
    final usuario = _usuarioCtrl.text.trim().toLowerCase();
    final password = _passwordCtrl.text;

    setState(() {
      _cargando = true;
      _errorUsuarioServidor = null;
    });

    if (await AuthFirebase.usuarioExiste(usuario, "Pasajero")) {
      if (!mounted) return;
      setState(() {
        _cargando = false;
        _errorUsuarioServidor = "Ese usuario ya está en uso. Elige otro.";
      });
      return;
    }

    try {
      await AuthFirebase.registrar(
        rol: "Pasajero",
        nombre: nombre,
        usuario: usuario,
        password: password,
        telefono: telefono,
        correo: correo,
      );
    } catch (e) {
      if (!mounted) return;
      final msg = mensajeLimpio(e);
      setState(() {
        _cargando = false;
        if (msg.contains('ya está en uso')) {
          _errorUsuarioServidor = "Ese usuario ya está en uso. Elige otro.";
        } else {
          _errorGeneral = "No se pudo completar el registro: $msg";
        }
      });
      return;
    }

    if (!mounted) return;
    setState(() => _cargando = false);
    mostrarSnack(context, "Registro completado con éxito. Ya puedes iniciar sesión.");
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const PantallaLogin()),
      (route) => route.isFirst,
    );
  }

  @override
  Widget build(BuildContext context) {
    final hayErroresVisibles = _verErrores && !_todoValido;

    return Scaffold(
      backgroundColor: MyApp.azulPrincipal,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 450),
                child: Container(
                  padding: const EdgeInsets.all(28.0),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(24)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        "Registro de Pasajero",
                        style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 20),
                      CampoTexto(
                        controller: _nombreCtrl,
                        etiqueta: "Nombre Completo *",
                        hint: "Ej. María Martínez",
                        maxLength: 60,
                        capitalizacion: TextCapitalization.words,
                        onChanged: _refrescar,
                        error: _ver(() => Validar.nombre(_nombreCtrl.text)),
                      ),
                      const SizedBox(height: 12),
                      CampoTexto(
                        controller: _telefonoCtrl,
                        etiqueta: "Celular *",
                        hint: "Ej. 3001234567",
                        teclado: TextInputType.phone,
                        maxLength: 10,
                        formatos: [FilteringTextInputFormatter.digitsOnly],
                        onChanged: _refrescar,
                        error: _ver(() => Validar.celular(_telefonoCtrl.text)),
                      ),
                      const SizedBox(height: 12),
                      CampoTexto(
                        controller: _correoCtrl,
                        etiqueta: "Correo electrónico *",
                        hint: "Ej. maria@gmail.com",
                        teclado: TextInputType.emailAddress,
                        formatos: [FilteringTextInputFormatter.deny(RegExp(r'\s'))],
                        onChanged: _refrescar,
                        error: _ver(() => Validar.correo(_correoCtrl.text)),
                      ),
                      const SizedBox(height: 20),
                      const Divider(),
                      const SizedBox(height: 8),
                      const Text(
                        "Crea tu acceso",
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: MyApp.azulPrincipal),
                      ),
                      const SizedBox(height: 12),
                      CampoTexto(
                        controller: _usuarioCtrl,
                        etiqueta: "Usuario *",
                        hint: "Ej. mariam",
                        ayuda: "De 3 a 20 caracteres: letras, números, punto, guion o guion bajo.",
                        maxLength: 20,
                        formatos: [FilteringTextInputFormatter.deny(RegExp(r'\s'))],
                        onChanged: (_) => setState(() => _errorUsuarioServidor = null),
                        error: _errorUsuarioServidor ?? _ver(() => Validar.usuario(_usuarioCtrl.text)),
                      ),
                      const SizedBox(height: 12),
                      CampoPassword(
                        controller: _passwordCtrl,
                        hint: "Mínimo 8 caracteres",
                        onChanged: _refrescar,
                        error: _ver(() => Validar.password(_passwordCtrl.text)),
                      ),
                      ReglasPassword(controller: _passwordCtrl),
                      const SizedBox(height: 12),
                      CampoPassword(
                        controller: _confirmarCtrl,
                        etiqueta: "Confirmar contraseña *",
                        hint: "Repite tu contraseña",
                        onChanged: _refrescar,
                        error: _ver(() => Validar.confirmar(_passwordCtrl.text, _confirmarCtrl.text)),
                      ),
                      if (_errorGeneral != null) ...[
                        const SizedBox(height: 16),
                        CajaError(_errorGeneral!),
                      ],
                      if (hayErroresVisibles) ...[
                        const SizedBox(height: 16),
                        const CajaError("Corrige los campos marcados en rojo para continuar."),
                      ],
                      const SizedBox(height: 24),
                      SizedBox(
                        width: double.infinity,
                        height: 50,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: MyApp.azulPrincipal,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          ),
                          onPressed: _cargando ? null : _validar,
                          child: _cargando
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                                )
                              : const Text(
                                  "Registrarme",
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                ),
                        ),
                      )
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 5.1 PUERTA DEL CONDUCTOR
// Solo deja entrar al panel del conductor si su cuenta está aprobada y sus
// documentos (licencia y SOAT) están vigentes. Si no, muestra el estado.
// ----------------------------------------------------

/// Decide a qué pantalla va cada persona según su rol.
Widget pantallaPorRol(UsuarioRegistrado u) {
  if (u.rol == "Administrador") return PanelAdmin(usuario: u);
  if (u.rol == "Pasajero") return HomePasajero(usuario: u);
  return PuertaConductor(usuario: u);
}

class PuertaConductor extends StatefulWidget {
  final UsuarioRegistrado usuario;

  const PuertaConductor({super.key, required this.usuario});

  @override
  State<PuertaConductor> createState() => _PuertaConductorState();
}

class _PuertaConductorState extends State<PuertaConductor> {
  late UsuarioRegistrado _u = widget.usuario;
  bool _actualizando = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    // Mientras la cuenta no esté aprobada, revisamos el estado cada 15 segundos.
    _timer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && !_actualizando) _actualizar(silencioso: true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _actualizar({bool silencioso = false}) async {
    if (!silencioso) setState(() => _actualizando = true);
    final nuevo = await AuthFirebase.sesionGuardada();
    if (!mounted) return;
    setState(() {
      _actualizando = false;
      if (nuevo != null) _u = nuevo;
    });

    if (_u.puedeRecibirViajes) {
      _timer?.cancel();
      return;
    }
    if (silencioso) return;

    if (nuevo == null) {
      mostrarSnack(context, "No se pudo actualizar. Revisa tu conexión.", esError: true);
    } else {
      mostrarSnack(context, "Todavía no hay cambios en tu cuenta.", color: Colors.blueGrey);
    }
  }

  void _cerrarSesion() {
    AuthFirebase.cerrarSesion();
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const Portada()),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_u.puedeRecibirViajes) return HomeConductor(usuario: _u);

    IconData icono = Icons.hourglass_top_rounded;
    Color colorIcono = MyApp.azulPrincipal;
    String titulo = "Tu cuenta está en revisión";
    String etiqueta = "Pendiente de revisión";
    String mensaje =
        "Estamos validando tu licencia, tu SOAT y los datos de tu moto. Cuando todo esté en orden podrás recibir viajes.";

    final estado = _u.estadoCuenta;
    if (estado == 'rechazado') {
      icono = Icons.cancel_outlined;
      colorIcono = Colors.redAccent;
      titulo = "Tu cuenta no fue aprobada";
      etiqueta = "Rechazada";
      final motivo = _u.motivoRechazo;
      mensaje = (motivo != null && motivo.trim().isNotEmpty)
          ? motivo.trim()
          : "Revisamos tus datos y no pudimos aprobar tu cuenta. Comunícate con soporte para corregirlos.";
    } else if (estado == 'aprobado') {
      // Cuenta aprobada, pero con documentos vencidos.
      icono = Icons.event_busy_outlined;
      colorIcono = Colors.orange;
      titulo = "Documentos vencidos";
      etiqueta = "Documentos vencidos";
      final cuales = (_u.licenciaVencida && _u.soatVencido)
          ? "tu licencia de conducción y tu SOAT"
          : (_u.licenciaVencida ? "tu licencia de conducción" : "tu SOAT");
      mensaje =
          "Venció $cuales. Actualiza tus documentos con soporte para volver a recibir viajes.";
    }

    final mensajeEquipo = (_u.mensajeRevision ?? '').trim();

    return Scaffold(
      backgroundColor: MyApp.azulPrincipal,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 450),
                child: Container(
                  padding: const EdgeInsets.all(28.0),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black26,
                        blurRadius: 15,
                        offset: Offset(0, 5),
                      )
                    ],
                  ),
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(18),
                        decoration: const BoxDecoration(
                          color: Color(0x140C56C8),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(icono, size: 56, color: colorIcono),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        titulo,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.black12,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          etiqueta,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        mensaje,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 14, color: Colors.black54),
                      ),
                      if (mensajeEquipo.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0x140C56C8),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                "Mensaje del equipo de Rapxi",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: MyApp.azulPrincipal,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                mensajeEquipo,
                                style: const TextStyle(fontSize: 14, color: Colors.black87),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 24),
                      SizedBox(
                        width: double.infinity,
                        height: 50,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: MyApp.azulPrincipal,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          ),
                          onPressed: _actualizando ? null : () => _actualizar(),
                          child: _actualizando
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                                )
                              : const Text(
                                  "Actualizar estado",
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: _cerrarSesion,
                        child: const Text(
                          "Cerrar sesión",
                          style: TextStyle(color: Colors.black54, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 5.2 PANEL DE ADMINISTRADOR
// Lista a los conductores, permite revisar sus datos, contactarlos por
// WhatsApp, dejarles un mensaje y aprobarlos o rechazarlos.
// ----------------------------------------------------
class PanelAdmin extends StatefulWidget {
  final UsuarioRegistrado usuario;

  const PanelAdmin({super.key, required this.usuario});

  @override
  State<PanelAdmin> createState() => _PanelAdminState();
}

class _PanelAdminState extends State<PanelAdmin> {
  List<UsuarioRegistrado> _conductores = [];
  bool _cargando = true;
  String? _error;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _cargar();
    // Se actualiza sola cada 20 segundos para ver los registros nuevos.
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _cargar(silencioso: true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _cargar({bool silencioso = false}) async {
    if (!silencioso) {
      setState(() {
        _cargando = true;
        _error = null;
      });
    }
    try {
      final lista = await AuthFirebase.listarConductores();
      if (!mounted) return;
      setState(() {
        _conductores = lista;
        _cargando = false;
        _error = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _cargando = false;
        if (!silencioso) _error = "No se pudo cargar la lista. Revisa tu conexión.";
      });
    }
  }

  List<UsuarioRegistrado> _filtrar(String grupo) {
    return _conductores.where((c) {
      final e = c.estadoCuenta;
      if (grupo == 'aprobado') return e == 'aprobado';
      if (grupo == 'rechazado') return e == 'rechazado';
      return e != 'aprobado' && e != 'rechazado';
    }).toList();
  }

  Future<void> _abrirDetalle(UsuarioRegistrado c) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => DetalleConductorAdmin(conductor: c, admin: widget.usuario),
      ),
    );
    if (mounted) _cargar(silencioso: true);
  }

  void _cerrarSesion() {
    AuthFirebase.cerrarSesion();
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const Portada()),
      (route) => false,
    );
  }

  Widget _tarjeta(UsuarioRegistrado c) {
    final vencido = c.licenciaVencida || c.soatVencido;
    final inicial = c.nombre.trim().isEmpty ? "?" : c.nombre.trim()[0].toUpperCase();
    final moto = c.descripcionMoto.isEmpty ? "Moto sin datos" : c.descripcionMoto;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(color: Colors.black12, blurRadius: 6, offset: Offset(0, 2)),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => _abrirDetalle(c),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                CircleAvatar(
                  backgroundColor: MyApp.azulPrincipal,
                  child: Text(
                    inicial,
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        c.nombre,
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        "$moto · Placa ${c.placa ?? '-'}",
                        style: const TextStyle(fontSize: 12.5, color: Colors.black54),
                      ),
                      if (vencido) ...[
                        const SizedBox(height: 4),
                        const Text(
                          "Documentos vencidos",
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: Colors.redAccent,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, color: Colors.black38),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _lista(List<UsuarioRegistrado> items, String vacio) {
    return RefreshIndicator(
      onRefresh: () => _cargar(silencioso: true),
      child: items.isEmpty
          ? ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                const SizedBox(height: 120),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      vacio,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.black54),
                    ),
                  ),
                ),
              ],
            )
          : ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              itemCount: items.length,
              itemBuilder: (context, i) => _tarjeta(items[i]),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pendientes = _filtrar('pendiente');
    final aprobados = _filtrar('aprobado');
    final rechazados = _filtrar('rechazado');

    Widget cuerpo;
    if (_cargando) {
      cuerpo = const Center(child: CircularProgressIndicator());
    } else if (_error != null) {
      cuerpo = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.black54)),
              const SizedBox(height: 12),
              ElevatedButton(onPressed: () => _cargar(), child: const Text("Reintentar")),
            ],
          ),
        ),
      );
    } else {
      cuerpo = TabBarView(
        children: [
          _lista(pendientes, "No hay conductores pendientes por revisar."),
          _lista(aprobados, "Todavía no has aprobado a ningún conductor."),
          _lista(rechazados, "No hay conductores rechazados."),
        ],
      );
    }

    return DefaultTabController(
      length: 3,
      child: Scaffold(
        backgroundColor: const Color(0xFFF3F6FB),
        appBar: AppBar(
          backgroundColor: MyApp.azulPrincipal,
          foregroundColor: Colors.white,
          title: const Text(
            "Panel de administrador",
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
          ),
          actions: [
            IconButton(
              tooltip: "Actualizar",
              icon: const Icon(Icons.refresh),
              onPressed: () => _cargar(),
            ),
            IconButton(
              tooltip: "Cerrar sesión",
              icon: const Icon(Icons.logout),
              onPressed: _cerrarSesion,
            ),
          ],
          bottom: TabBar(
            indicatorColor: Colors.white,
            labelColor: Colors.white,
            unselectedLabelColor: Colors.white70,
            tabs: [
              Tab(text: "Pendientes (${pendientes.length})"),
              Tab(text: "Aprobados (${aprobados.length})"),
              Tab(text: "Rechazados (${rechazados.length})"),
            ],
          ),
        ),
        body: cuerpo,
      ),
    );
  }
}

class DetalleConductorAdmin extends StatefulWidget {
  final UsuarioRegistrado conductor;
  final UsuarioRegistrado admin;

  const DetalleConductorAdmin({
    super.key,
    required this.conductor,
    required this.admin,
  });

  @override
  State<DetalleConductorAdmin> createState() => _DetalleConductorAdminState();
}

class _DetalleConductorAdminState extends State<DetalleConductorAdmin> {
  late final TextEditingController _mensajeCtrl =
      TextEditingController(text: widget.conductor.mensajeRevision ?? '');
  late final TextEditingController _notaCtrl =
      TextEditingController(text: widget.conductor.notaInterna ?? '');
  bool _guardando = false;

  UsuarioRegistrado get _c => widget.conductor;

  @override
  void dispose() {
    _mensajeCtrl.dispose();
    _notaCtrl.dispose();
    super.dispose();
  }

  // ---------- Contacto ----------

  String _soloDigitos() => (_c.telefono ?? '').replaceAll(RegExp(r'\D'), '');

  /// Número con indicativo de Colombia para el enlace de WhatsApp.
  String _telefonoWhatsapp() {
    final d = _soloDigitos();
    return d.length == 10 ? '57$d' : d;
  }

  Future<void> _abrirUrl(Uri uri, String mensajeError) async {
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) mostrarSnack(context, mensajeError, esError: true);
    } catch (_) {
      if (mounted) mostrarSnack(context, mensajeError, esError: true);
    }
  }

  void _whatsapp() {
    final tel = _telefonoWhatsapp();
    if (tel.isEmpty) {
      mostrarSnack(context, "Este conductor no tiene celular registrado.", esError: true);
      return;
    }
    final primerNombre = _c.nombre.trim().split(RegExp(r'\s+')).first;
    final texto =
        "Hola $primerNombre, te escribimos de Rapxi por tu registro como conductor. Queremos validar unos datos contigo, ¿tienes un momento?";
    _abrirUrl(
      Uri.parse("https://wa.me/$tel?text=${Uri.encodeComponent(texto)}"),
      "No se pudo abrir WhatsApp. Copia el número e inténtalo manualmente.",
    );
  }

  void _llamar() {
    final tel = _soloDigitos();
    if (tel.isEmpty) {
      mostrarSnack(context, "Este conductor no tiene celular registrado.", esError: true);
      return;
    }
    _abrirUrl(
      Uri(scheme: 'tel', path: tel),
      "No se pudo iniciar la llamada. Copia el número e inténtalo manualmente.",
    );
  }

  Future<void> _copiarNumero() async {
    await Clipboard.setData(ClipboardData(text: _c.telefono ?? ''));
    if (!mounted) return;
    mostrarSnack(context, "Número copiado.");
  }

  // ---------- Guardar ----------

  Future<void> _guardarCampos(Map<String, dynamic> cambios, String mensajeOk) async {
    setState(() => _guardando = true);
    try {
      await AuthFirebase.actualizarPerfil(_c.uid, cambios);
      if (!mounted) return;
      setState(() => _guardando = false);
      mostrarSnack(context, mensajeOk);
    } catch (e) {
      if (!mounted) return;
      setState(() => _guardando = false);
      mostrarSnack(context, "No se pudo guardar: $e", esError: true);
    }
  }

  Future<bool> _confirmar(String titulo, String texto, String textoBoton) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(titulo),
        content: Text(texto),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text("Cancelar"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(textoBoton),
          ),
        ],
      ),
    );
    return r == true;
  }

  Future<void> _cambiarEstado(String estado, {String? motivo, required String mensajeOk}) async {
    setState(() => _guardando = true);
    try {
      await AuthFirebase.actualizarPerfil(_c.uid, {
        'estado': estado,
        'motivoRechazo': motivo,
        'revisadoPor': widget.admin.usuario,
        'fechaRevision': DateTime.now().toIso8601String(),
        'mensajeRevision': _mensajeCtrl.text.trim(),
        'notaInterna': _notaCtrl.text.trim(),
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _guardando = false);
      mostrarSnack(context, "No se pudo guardar: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, mensajeOk);
    Navigator.pop(context, true);
  }

  Future<void> _aprobar() async {
    final vencido = _c.licenciaVencida || _c.soatVencido;
    final texto = vencido
        ? "${_c.nombre} tiene documentos vencidos. Si lo apruebas, no podrá recibir viajes hasta que los actualice. ¿Aprobar de todas formas?"
        : "${_c.nombre} podrá empezar a recibir viajes. ¿Aprobar?";
    if (!await _confirmar("Aprobar conductor", texto, "Aprobar")) return;
    await _cambiarEstado('aprobado', mensajeOk: "${_c.nombre} fue aprobado.");
  }

  Future<void> _rechazar({required bool suspender}) async {
    if (!mounted) return;
    final motivo = await showDialog<String>(
      context: context,
      builder: (ctx) => _DialogoMotivo(
        titulo: suspender ? "Suspender conductor" : "Rechazar conductor",
        ayuda: "Escribe el motivo. El conductor lo verá en su pantalla.",
        textoBoton: suspender ? "Suspender" : "Rechazar",
      ),
    );
    if (motivo == null) return;
    await _cambiarEstado(
      'rechazado',
      motivo: motivo,
      mensajeOk: suspender ? "${_c.nombre} fue suspendido." : "${_c.nombre} fue rechazado.",
    );
  }

  // ---------- Piezas de la pantalla ----------

  Widget _seccion(String titulo, List<Widget> hijos) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(color: Colors.black12, blurRadius: 6, offset: Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            titulo,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
              color: MyApp.azulPrincipal,
            ),
          ),
          const SizedBox(height: 10),
          ...hijos,
        ],
      ),
    );
  }

  Widget _fila(String etiqueta, String? valor, {Color? colorValor}) {
    final v = (valor == null || valor.trim().isEmpty) ? "-" : valor.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 120,
            child: Text(etiqueta, style: const TextStyle(fontSize: 13, color: Colors.black54)),
          ),
          Expanded(
            child: Text(
              v,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: colorValor ?? Colors.black87,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _filaDocumento(String etiqueta, String? numero, String? iso, bool vencido) {
    final f = iso == null ? null : DateTime.tryParse(iso);
    final fecha = f == null ? "sin fecha" : _fechaLegible(f);
    final estado = f == null ? "" : (vencido ? "  ·  VENCIDO" : "  ·  Vigente");
    return _fila(
      etiqueta,
      "N° ${(numero == null || numero.trim().isEmpty) ? '-' : numero.trim()}\nVence: $fecha$estado",
      colorValor: f == null ? null : (vencido ? Colors.redAccent : const Color(0xFF2E9E5B)),
    );
  }

  Widget _botonContacto(IconData icono, String texto, Color color, VoidCallback onTap) {
    return Expanded(
      child: SizedBox(
        height: 46,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: color,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          ),
          onPressed: _guardando ? null : onTap,
          icon: Icon(icono, size: 18),
          label: Text(
            texto,
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold),
          ),
        ),
      ),
    );
  }

  Widget _botonGuardar(String texto, VoidCallback onTap) {
    return Align(
      alignment: Alignment.centerRight,
      child: TextButton(
        onPressed: _guardando ? null : onTap,
        child: Text(texto, style: const TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final estado = _c.estadoCuenta;
    final fechaRev = _c.fechaRevision == null ? null : DateTime.tryParse(_c.fechaRevision!);
    final yaRevisado = (_c.revisadoPor ?? '').isNotEmpty;

    String textoEstado = "Pendiente de revisión";
    Color colorEstado = Colors.orange;
    if (estado == 'aprobado') {
      textoEstado = "Aprobado";
      colorEstado = const Color(0xFF2E9E5B);
    } else if (estado == 'rechazado') {
      textoEstado = "Rechazado";
      colorEstado = Colors.redAccent;
    }

    return Scaffold(
      backgroundColor: const Color(0xFFF3F6FB),
      appBar: AppBar(
        backgroundColor: MyApp.azulPrincipal,
        foregroundColor: Colors.white,
        title: const Text(
          "Revisar conductor",
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _seccion("Estado de la cuenta", [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: colorEstado,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        textoEstado,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                    if (yaRevisado) ...[
                      const SizedBox(height: 8),
                      Text(
                        "Última revisión: ${_c.revisadoPor}${fechaRev == null ? '' : ' el ${_fechaLegible(fechaRev)}'}",
                        style: const TextStyle(fontSize: 12.5, color: Colors.black54),
                      ),
                    ],
                    if (estado == 'rechazado' && (_c.motivoRechazo ?? '').trim().isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        "Motivo: ${_c.motivoRechazo!.trim()}",
                        style: const TextStyle(fontSize: 12.5, color: Colors.black87),
                      ),
                    ],
                  ]),
                  _seccion("Datos personales", [
                    _fila("Nombre", _c.nombre),
                    _fila("Documento", "${_c.tipoDocumento ?? 'Cédula'}\n${_c.cedula ?? '-'}"),
                    _fila("Celular", _c.telefono),
                    _fila("Correo", _c.correo),
                    _fila("Usuario", _c.usuario),
                  ]),
                  _seccion("Moto", [
                    _fila("Placa", _c.placa),
                    _fila("Marca", _c.marca),
                    _fila("Modelo", _c.modelo),
                    _fila("Color", _c.color),
                  ]),
                  _seccion("Documentos", [
                    _filaDocumento("Licencia", _c.licenciaNumero, _c.licenciaVence, _c.licenciaVencida),
                    _filaDocumento("SOAT", _c.soatNumero, _c.soatVence, _c.soatVencido),
                  ]),
                  _seccion("Contactar al conductor", [
                    Row(
                      children: [
                        _botonContacto(
                          Icons.chat_outlined,
                          "WhatsApp",
                          const Color(0xFF25D366),
                          _whatsapp,
                        ),
                        const SizedBox(width: 8),
                        _botonContacto(
                          Icons.call_outlined,
                          "Llamar",
                          MyApp.azulPrincipal,
                          _llamar,
                        ),
                        const SizedBox(width: 8),
                        _botonContacto(
                          Icons.copy_outlined,
                          "Copiar",
                          Colors.blueGrey,
                          _copiarNumero,
                        ),
                      ],
                    ),
                  ]),
                  _seccion("Mensaje para el conductor", [
                    const Text(
                      "Lo verá en su pantalla de espera. Ej. «Falta que me confirmes tu SOAT».",
                      style: TextStyle(fontSize: 12.5, color: Colors.black54),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _mensajeCtrl,
                      maxLines: 3,
                      decoration: decoracionCampo(hint: "Escribe un mensaje..."),
                    ),
                    _botonGuardar(
                      "Guardar mensaje",
                      () => _guardarCampos(
                        {'mensajeRevision': _mensajeCtrl.text.trim()},
                        "Mensaje guardado. El conductor lo verá en su pantalla.",
                      ),
                    ),
                  ]),
                  _seccion("Nota interna (solo la ves tú)", [
                    TextField(
                      controller: _notaCtrl,
                      maxLines: 3,
                      decoration: decoracionCampo(hint: "Ej. Hablé con él, dice que renueva el SOAT el lunes."),
                    ),
                    _botonGuardar(
                      "Guardar nota",
                      () => _guardarCampos(
                        {'notaInterna': _notaCtrl.text.trim()},
                        "Nota guardada.",
                      ),
                    ),
                  ]),
                  const SizedBox(height: 4),
                  if (estado != 'aprobado')
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2E9E5B),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                        ),
                        onPressed: _guardando ? null : _aprobar,
                        child: _guardando
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                              )
                            : const Text(
                                "Aprobar conductor",
                                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                              ),
                      ),
                    ),
                  if (estado == 'pendiente' || (estado != 'aprobado' && estado != 'rechazado')) ...[
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Colors.redAccent),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                        ),
                        onPressed: _guardando ? null : () => _rechazar(suspender: false),
                        child: const Text(
                          "Rechazar",
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: Colors.redAccent,
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (estado == 'aprobado')
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Colors.redAccent),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                        ),
                        onPressed: _guardando ? null : () => _rechazar(suspender: true),
                        child: const Text(
                          "Suspender conductor",
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: Colors.redAccent,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Cuadro de diálogo que pide un motivo (obligatorio) y lo devuelve.
class _DialogoMotivo extends StatefulWidget {
  final String titulo;
  final String ayuda;
  final String textoBoton;

  const _DialogoMotivo({
    required this.titulo,
    required this.ayuda,
    required this.textoBoton,
  });

  @override
  State<_DialogoMotivo> createState() => _DialogoMotivoState();
}

class _DialogoMotivoState extends State<_DialogoMotivo> {
  final TextEditingController _ctrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _enviar() {
    final texto = _ctrl.text.trim();
    if (texto.length < 5) {
      setState(() => _error = "Escribe un motivo (mínimo 5 caracteres).");
      return;
    }
    Navigator.pop(context, texto);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.titulo),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.ayuda, style: const TextStyle(fontSize: 13, color: Colors.black54)),
          const SizedBox(height: 10),
          TextField(
            controller: _ctrl,
            autofocus: true,
            maxLines: 3,
            decoration: InputDecoration(
              hintText: "Ej. El SOAT está vencido",
              errorText: _error,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text("Cancelar"),
        ),
        TextButton(
          onPressed: _enviar,
          child: Text(widget.textoBoton),
        ),
      ],
    );
  }
}

// ----------------------------------------------------
// 5.9 RUTAS POR LAS CALLES (OSRM + OpenStreetMap)
// ----------------------------------------------------

/// Ruta ya calculada: los puntos que siguen las calles y los km reales.
class RutaCalculada {
  final List<LatLng> puntos;
  final double km;
  const RutaCalculada(this.puntos, this.km);
}

/// Pide a OSRM (servidor gratuito basado en OpenStreetMap) la ruta por las
/// calles entre dos puntos. Si algo falla devuelve null y la pantalla usa
/// una línea recta aproximada para no quedarse sin nada que mostrar.
class ServicioRutas {
  ServicioRutas._();

  static final Map<String, RutaCalculada> _cache = {};

  static String _clave(LatLng a, LatLng b) =>
      '${a.latitude.toStringAsFixed(5)},${a.longitude.toStringAsFixed(5)}|'
      '${b.latitude.toStringAsFixed(5)},${b.longitude.toStringAsFixed(5)}';

  static Future<RutaCalculada?> calcular(LatLng origen, LatLng destino) async {
    final clave = _clave(origen, destino);
    final guardada = _cache[clave];
    if (guardada != null) return guardada;

    try {
      final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/'
        '${origen.longitude},${origen.latitude};${destino.longitude},${destino.latitude}'
        '?overview=full&geometries=geojson&alternatives=false&steps=false',
      );
      final resp = await http.get(url).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;

      final cuerpo = jsonDecode(resp.body) as Map<String, dynamic>;
      if (cuerpo['code'] != 'Ok') return null;
      final rutas = cuerpo['routes'] as List;
      if (rutas.isEmpty) return null;

      final ruta = rutas.first as Map<String, dynamic>;
      final coordenadas = ruta['geometry']['coordinates'] as List;
      final puntos = coordenadas.map<LatLng>((c) {
        final p = c as List;
        return LatLng((p[1] as num).toDouble(), (p[0] as num).toDouble());
      }).toList();
      if (puntos.length < 2) return null;

      // OSRM pega la ruta a la calle más cercana; unimos los extremos con los
      // puntos reales para que la línea llegue hasta los marcadores.
      final completa = <LatLng>[origen, ...puntos, destino];
      final km = (ruta['distance'] as num).toDouble() / 1000;

      final resultado = RutaCalculada(completa, km);
      _cache[clave] = resultado;
      return resultado;
    } catch (_) {
      return null;
    }
  }
}

// ----------------------------------------------------
// 6. HOME PASAJERO (MAPA CON RUTA POR LAS CALLES + TARJETA FLOTANTE ARRIBA A LA IZQUIERDA)
// ----------------------------------------------------

class _MotoSimulada {
  final LatLng punto;
  final String etiqueta;
  const _MotoSimulada(this.punto, this.etiqueta);
}

class HomePasajero extends StatefulWidget {
  final UsuarioRegistrado usuario;
  const HomePasajero({super.key, required this.usuario});

  @override
  State<HomePasajero> createState() => _HomePasajeroState();
}

class _HomePasajeroState extends State<HomePasajero> {
  static const LatLng _centroQuibdo = LatLng(5.6947, -76.6583);
  static const double _zoomInicial = 14;
  static const double _zoomMin = 10;
  static const double _zoomMax = 18;

  static const Map<String, LatLng> _lugares = {
    "Terminal de Transportes": LatLng(5.6922, -76.6260),
    "Aeropuerto El Caraño": LatLng(5.6908, -76.6412),
    "SENA Quibdó": LatLng(5.6850, -76.6423),
    "Cabí": LatLng(5.6780, -76.6490),
  };

  static const List<_MotoSimulada> _motos = [
    _MotoSimulada(LatLng(5.6975, -76.6610), "2 min"),
    _MotoSimulada(LatLng(5.6920, -76.6550), "5 min"),
    _MotoSimulada(LatLng(5.6990, -76.6520), "3 min"),
    _MotoSimulada(LatLng(5.6900, -76.6640), "6 min"),
  ];

  final MapController _mapController = MapController();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _destinoController = TextEditingController();
  final TextEditingController _precioController = TextEditingController();

  String _metodoPago = "Efectivo";
  LatLng _miUbicacion = _centroQuibdo;
  LatLng? _destinoPunto;
  bool _panelAbierto = true;
  bool _buscandoLugar = false;

  bool _cargandoUbicacion = true;

  // --- Ruta por las calles ---
  List<LatLng> _rutaPuntos = const [];
  double? _rutaKm; // km reales de la ruta (null mientras no llegue)
  bool _calculandoRuta = false;
  bool _rutaAproximada = false; // true si no se pudo trazar y se usa línea recta
  int _tokenRuta = 0; // para ignorar respuestas viejas
  String _ultimoPrecioAuto = ""; // último precio puesto por la app (no por la persona)

  @override
  void initState() {
    super.initState();
    _obtenerUbicacionReal();
  }

  /// Pide permiso y trae la ubicación GPS real. Si el usuario la niega o el
  /// GPS está apagado, se queda con el centro de Quibdó (_centroQuibdo) para
  /// que la app nunca se quede sin un punto de partida.
  Future<void> _obtenerUbicacionReal() async {
    try {
      final servicioActivo = await Geolocator.isLocationServiceEnabled();
      if (!servicioActivo) {
        if (mounted) mostrarSnack(context, "Activa el GPS para usar tu ubicación real.", esError: true);
        return;
      }

      var permiso = await Geolocator.checkPermission();
      if (permiso == LocationPermission.denied) {
        permiso = await Geolocator.requestPermission();
      }
      if (permiso == LocationPermission.denied || permiso == LocationPermission.deniedForever) {
        if (mounted) mostrarSnack(context, "Sin permiso de ubicación, se usará un punto por defecto.", esError: true);
        return;
      }

      final posicion = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      );

      if (!mounted) return;
      setState(() {
        _miUbicacion = LatLng(posicion.latitude, posicion.longitude);
        _rutaKm = null;
      });
      _centrarEnMiUbicacion();
      if (_destinoPunto != null) _trazarRuta();
    } catch (_) {
      if (mounted) mostrarSnack(context, "No se pudo obtener tu ubicación GPS.", esError: true);
    } finally {
      if (mounted) setState(() => _cargandoUbicacion = false);
    }
  }

  @override
  void dispose() {
    _mapController.dispose();
    _destinoController.dispose();
    _precioController.dispose();
    super.dispose();
  }

  // ---------- Distancia, precio y ruta ----------

  /// Km reales de la ruta si ya llegó; si no, un cálculo aproximado.
  double _kmDe(LatLng destino) {
    return _rutaKm ?? Tarifas.kmPorCalle(_miUbicacion, destino);
  }

  int _precioSugerido(LatLng destino) {
    return Tarifas.precioSugerido(_kmDe(destino));
  }

  /// Pone el precio sugerido. Si la persona ya escribió su propio valor,
  /// no se lo pisamos (salvo que se elija un destino nuevo).
  void _actualizarPrecioSugerido(LatLng destino, {bool forzar = false}) {
    final actual = _precioController.text.trim();
    if (!forzar && actual.isNotEmpty && actual != _ultimoPrecioAuto) return;
    final nuevo = _precioSugerido(destino).toString();
    _ultimoPrecioAuto = nuevo;
    _precioController.text = nuevo;
  }

  /// Pide la ruta por las calles entre mi ubicación y el destino.
  Future<void> _trazarRuta() async {
    final destino = _destinoPunto;
    final token = ++_tokenRuta;
    if (destino == null) return;

    final origen = _miUbicacion;
    setState(() => _calculandoRuta = true);

    final ruta = await ServicioRutas.calcular(origen, destino);
    if (!mounted || token != _tokenRuta) return;

    setState(() {
      _calculandoRuta = false;
      if (ruta == null) {
        _rutaPuntos = [origen, destino];
        _rutaKm = null;
        _rutaAproximada = true;
      } else {
        _rutaPuntos = ruta.puntos;
        _rutaKm = ruta.km;
        _rutaAproximada = false;
      }
      _actualizarPrecioSugerido(destino);
    });

    _encuadrarRuta(_rutaPuntos);

    if (ruta == null) {
      mostrarSnack(
        context,
        "No se pudo trazar la ruta por las calles (revisa tu internet). Se muestra una línea aproximada.",
        esError: true,
      );
    }
  }

  /// Ajusta la cámara para que se vea toda la ruta, dejando espacio para la
  /// tarjeta flotante (a la izquierda en pantallas anchas, arriba en celulares).
  void _encuadrarRuta(List<LatLng> puntos) {
    if (puntos.length < 2 || !mounted) return;
    final tam = MediaQuery.of(context).size;
    final EdgeInsets margen = tam.width >= 700
        ? const EdgeInsets.fromLTRB(410, 90, 100, 70)
        : EdgeInsets.fromLTRB(40, tam.height * (_panelAbierto ? 0.52 : 0.26), 80, 90);
    try {
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: LatLngBounds.fromPoints(puntos),
          padding: margen,
          maxZoom: 16.5,
        ),
      );
    } catch (_) {
      _mapController.move(centroDePuntos(puntos), zoomParaPuntos(puntos));
    }
  }

  void _limpiarDestino() {
    _tokenRuta++;
    setState(() {
      _destinoPunto = null;
      _destinoController.clear();
      _precioController.clear();
      _ultimoPrecioAuto = "";
      _rutaPuntos = const [];
      _rutaKm = null;
      _calculandoRuta = false;
      _rutaAproximada = false;
    });
  }

  void _aplicarDestino(LatLng punto, String texto) {
    setState(() {
      _destinoPunto = punto;
      _destinoController.text = texto;
      _rutaPuntos = const [];
      _rutaKm = null;
      _rutaAproximada = false;
      _actualizarPrecioSugerido(punto, forzar: true);
    });
    _trazarRuta();
  }

  void _seleccionarFrecuente(String nombre) {
    final punto = _lugares[nombre];
    if (punto == null) return;
    _aplicarDestino(punto, nombre);
  }

  /// Busca cualquier barrio o lugar de Quibdó
  Future<void> _buscarLugarEnQuibdo(String texto) async {
    final query = texto.trim();
    if (query.isEmpty) return;

    for (final clave in _lugares.keys) {
      if (clave.toLowerCase().contains(query.toLowerCase())) {
        _aplicarDestino(_lugares[clave]!, clave);
        return;
      }
    }

    setState(() => _buscandoLugar = true);
    try {
      final url = Uri.parse(
        'https://nominatim.openstreetmap.org/search?q=${Uri.encodeComponent('$query, Quibdo, Choco')}&format=json&limit=1',
      );
      final resp = await http.get(url, headers: {'User-Agent': 'RapxiApp/1.0'});

      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as List;
        if (data.isNotEmpty) {
          final lat = double.parse(data[0]['lat']);
          final lon = double.parse(data[0]['lon']);
          final nombreEncontrado = data[0]['display_name'].split(',').first;
          _aplicarDestino(LatLng(lat, lon), nombreEncontrado);
        } else {
          if (mounted) {
            mostrarSnack(context, "No se encontró '$query' en Quibdó. Intenta tocar el punto en el mapa.", esError: true);
          }
        }
      }
    } catch (_) {
      if (mounted) mostrarSnack(context, "Error de red al buscar la dirección.", esError: true);
    } finally {
      if (mounted) setState(() => _buscandoLugar = false);
    }
  }

  /// Obtiene la dirección o nombre de la calle/barrio al tocar el mapa (Geocodificación Inversa)
  Future<void> _elegirDestinoEnMapa(LatLng punto) async {
    setState(() {
      _destinoPunto = punto;
      _destinoController.text = "Cargando dirección...";
      _rutaPuntos = const [];
      _rutaKm = null;
      _rutaAproximada = false;
      _actualizarPrecioSugerido(punto, forzar: true);
    });
    _trazarRuta();

    try {
      final url = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse?lat=${punto.latitude}&lon=${punto.longitude}&format=json',
      );
      final resp = await http.get(url, headers: {'User-Agent': 'RapxiApp/1.0'});

      // Si la persona tocó otro punto mientras tanto, ignoramos esta respuesta.
      if (!mounted || _destinoPunto != punto) return;

      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        final address = data['address'] as Map<String, dynamic>?;

        String nombreReal = "Ubicación seleccionada";
        if (address != null) {
          final calle = address['road'] ?? address['pedestrian'] ?? address['suburb'] ?? address['neighbourhood'] ?? address['quarter'];
          final barrio = address['suburb'] ?? address['neighbourhood'] ?? address['residential'];

          if (calle != null && barrio != null && calle != barrio) {
            nombreReal = "$calle, $barrio";
          } else if (calle != null) {
            nombreReal = "$calle";
          } else if (barrio != null) {
            nombreReal = "Barrio $barrio";
          } else if (data['display_name'] != null) {
            nombreReal = (data['display_name'] as String).split(',').first;
          }
        }

        setState(() {
          _destinoController.text = nombreReal;
        });
      } else {
        setState(() => _destinoController.text = "Ubicación seleccionada");
      }
    } catch (_) {
      if (mounted && _destinoPunto == punto) {
        setState(() => _destinoController.text = "Ubicación seleccionada");
      }
    }
  }

  void _moverMiUbicacion(LatLng punto) {
    setState(() {
      _miUbicacion = punto;
      _rutaKm = null;
      final destino = _destinoPunto;
      if (destino != null) {
        _actualizarPrecioSugerido(destino);
      }
    });
    if (_destinoPunto != null) _trazarRuta();
  }

  void _zoom(double cambio) {
    final camara = _mapController.camera;
    final nuevoZoom = (camara.zoom + cambio).clamp(_zoomMin, _zoomMax).toDouble();
    _mapController.move(camara.center, nuevoZoom);
  }

  void _centrarEnMiUbicacion() {
    _mapController.move(_miUbicacion, _zoomInicial);
  }

  void _abrirDetalle(Viaje viaje) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => DetalleViajeScreen(viaje: viaje, usuario: widget.usuario),
      ),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  bool _enviandoSolicitud = false;

  Future<void> _solicitarCarrera() async {
    if (_enviandoSolicitud) return;

    final activo = await ViajesFirebase.activoDePasajeroStream(widget.usuario.usuario).first;
    if (activo != null) {
      if (!mounted) return;
      mostrarSnack(
        context,
        "Ya tienes un viaje en curso. Termínalo o cancélalo antes de pedir otro.",
        esError: true,
      );
      return;
    }

    final destino = _destinoController.text.trim();
    if (destino.isEmpty) {
      mostrarSnack(context, "Ingresa tu destino para continuar.", esError: true);
      return;
    }

    int? precio;
    final textoPrecio = _precioController.text.trim();
    if (textoPrecio.isNotEmpty) {
      precio = int.tryParse(textoPrecio);
      if (precio == null || precio <= 0) {
        mostrarSnack(
          context,
          "El valor propuesto debe ser un número mayor que cero (ej. 6000).",
          esError: true,
        );
        return;
      }
    }

    setState(() => _enviandoSolicitud = true);
    final Viaje viaje;
    try {
      viaje = await ViajesFirebase.crear(
        pasajero: widget.usuario,
        destino: destino,
        metodoPago: _metodoPago,
        origen: _miUbicacion,
        destinoPunto: _destinoPunto,
        precio: precio,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _enviandoSolicitud = false);
      mostrarSnack(context, "No se pudo enviar la solicitud: $e", esError: true);
      return;
    }

    if (!mounted) return;
    setState(() => _enviandoSolicitud = false);
    _limpiarDestino();
    mostrarSnack(context, "Solicitud enviada. Esperando a que un conductor la acepte.");
    _abrirDetalle(viaje);
  }

  void _cerrarSesion() {
    AuthFirebase.cerrarSesion();
    Navigator.pop(context);
    mostrarSnack(context, "Has cerrado sesión correctamente.", color: Colors.blueGrey);
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const Portada()),
      (route) => false,
    );
  }

  // ---------- Piezas visuales ----------

  Widget _buildMotoPin(String info) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)],
          ),
          child: Text(info, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
        ),
        const Icon(Icons.two_wheeler, color: Colors.black87, size: 28),
      ],
    );
  }

  Widget _marcadorFlechaAzul() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: const BoxDecoration(
            color: MyApp.azulPrincipal,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(color: Colors.black38, blurRadius: 6, offset: Offset(0, 3)),
            ],
          ),
          child: const Icon(
            Icons.navigation_rounded,
            color: Colors.white,
            size: 24,
          ),
        ),
        const Icon(
          Icons.arrow_drop_down_rounded,
          color: MyApp.azulPrincipal,
          size: 22,
        ),
      ],
    );
  }

  /// Flecha azul con el nombre del destino encima, para que se entienda a dónde va.
  Widget _marcadorDestino(String texto) {
    final etiqueta = texto.trim();
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (etiqueta.isNotEmpty)
          Container(
            constraints: const BoxConstraints(maxWidth: 140),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
              boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)],
            ),
            child: Text(
              etiqueta,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
            ),
          ),
        const SizedBox(height: 2),
        _marcadorFlechaAzul(),
      ],
    );
  }

  Widget _botonMapa(IconData icono, String tooltip, VoidCallback onPressed) {
    return Material(
      elevation: 4,
      shape: const CircleBorder(),
      color: Colors.white,
      child: IconButton(
        icon: Icon(icono, color: Colors.black87),
        tooltip: tooltip,
        onPressed: onPressed,
      ),
    );
  }

  Widget _drawerTile(IconData icon, String title, {VoidCallback? onTap}) {
    return ListTile(
      leading: Icon(icon, color: Colors.black87),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w500)),
      onTap: onTap ?? () => Navigator.pop(context),
    );
  }

  Widget _bannerViajeActivo(Viaje viaje) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFFE8F0FC),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(viaje.iconoEstado, color: viaje.colorEstado),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(viaje.textoEstado, style: const TextStyle(fontWeight: FontWeight.bold)),
                Text(
                  viaje.destino,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.black54),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => _abrirDetalle(viaje),
            child: const Text("Ver viaje"),
          ),
        ],
      ),
    );
  }

  Widget _dato(IconData icono, String texto) {
    return Expanded(
      child: Column(
        children: [
          Icon(icono, size: 18, color: MyApp.azulPrincipal),
          const SizedBox(height: 4),
          Text(
            texto,
            textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _tarjetaEstimacion(LatLng destino) {
    if (_calculandoRuta) {
      return Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFFE8F0FC),
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Row(
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                "Trazando la mejor ruta por las calles…",
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
      );
    }

    final km = _kmDe(destino);
    final minutos = Tarifas.minutos(km);
    final sugerido = Tarifas.precioSugerido(km);

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFE8F0FC),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _dato(Icons.straighten, "${km.toStringAsFixed(1)} km"),
              _dato(Icons.schedule, "≈ $minutos min"),
              _dato(Icons.payments_outlined, "Sugerido ${formatearPrecio(sugerido)}"),
            ],
          ),
          if (_rutaAproximada)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                "No se pudo trazar por las calles: distancia aproximada.",
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, color: Colors.black54),
              ),
            ),
        ],
      ),
    );
  }

  String _resumenRuta(LatLng destino) {
    if (_calculandoRuta) return "Trazando ruta…";
    final km = _kmDe(destino);
    return "${km.toStringAsFixed(1)} km · ≈ ${Tarifas.minutos(km)} min · ${formatearPrecio(Tarifas.precioSugerido(km))}";
  }

  /// Barrita para abrir/cerrar la tarjeta flotante (toque o deslizar).
  Widget _manijaPanel() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _panelAbierto = !_panelAbierto),
      onVerticalDragEnd: (detalle) {
        final velocidad = detalle.primaryVelocity ?? 0;
        if (velocidad < -150) setState(() => _panelAbierto = false);
        if (velocidad > 150) setState(() => _panelAbierto = true);
      },
      child: SizedBox(
        width: double.infinity,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                _panelAbierto ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
                color: Colors.black45,
                size: 24,
              ),
            ),
            Container(
              width: 44,
              height: 5,
              margin: const EdgeInsets.only(bottom: 6),
              decoration: BoxDecoration(
                color: Colors.black26,
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _contenidoPanelCerrado(Viaje? viajeActivo, LatLng? destinoPunto) {
    final texto = _destinoController.text.trim();

    return SizedBox(
      width: double.infinity,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (viajeActivo != null) _bannerViajeActivo(viajeActivo),
          Row(
            children: [
              const Icon(Icons.navigation_rounded, color: MyApp.azulPrincipal),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      texto.isEmpty ? "¿A dónde vas?" : texto,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    if (destinoPunto != null)
                      Text(
                        _resumenRuta(destinoPunto),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: MyApp.azulPrincipal,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: () => setState(() => _panelAbierto = true),
                child: const Text("Pedir moto"),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _contenidoPanelAbierto(Viaje? viajeActivo, LatLng? destinoPunto) {
    final primerNombre = widget.usuario.nombre.split(' ').first;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.58),
      child: SingleChildScrollView(
        child: SizedBox(
          width: double.infinity,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                "Hola, $primerNombre 👋",
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
              const Text("¿A dónde vamos hoy?", style: TextStyle(color: Colors.grey)),
              const SizedBox(height: 10),
              if (viajeActivo != null) _bannerViajeActivo(viajeActivo),
              Row(
                children: [
                  const Icon(Icons.search, color: MyApp.azulPrincipal),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _destinoController,
                      textInputAction: TextInputAction.search,
                      onSubmitted: (texto) => _buscarLugarEnQuibdo(texto),
                      onChanged: (_) {
                        setState(() {
                          if (_destinoPunto != null) {
                            _tokenRuta++;
                            _destinoPunto = null;
                            _rutaPuntos = const [];
                            _rutaKm = null;
                            _calculandoRuta = false;
                            _rutaAproximada = false;
                          }
                        });
                      },
                      decoration: const InputDecoration(
                        hintText: "Ej. Cabí, Terminal, SENA...",
                        border: InputBorder.none,
                      ),
                    ),
                  ),
                  if (_buscandoLugar)
                    const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else ...[
                    if (_destinoController.text.isNotEmpty)
                      IconButton(
                        tooltip: "Quitar destino",
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                        icon: const Icon(Icons.close, color: Colors.grey, size: 20),
                        onPressed: _limpiarDestino,
                      ),
                    IconButton(
                      tooltip: "Buscar",
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                      icon: const Icon(Icons.arrow_forward, color: MyApp.azulPrincipal),
                      onPressed: () => _buscarLugarEnQuibdo(_destinoController.text),
                    ),
                  ],
                ],
              ),
              const Divider(),
              Row(
                children: [
                  const Icon(Icons.payments_outlined, color: Colors.green),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _precioController,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(
                        hintText: "Valor propuesto en \$ (opcional)",
                        border: InputBorder.none,
                      ),
                    ),
                  ),
                ],
              ),
              const Divider(),
              if (destinoPunto != null) _tarjetaEstimacion(destinoPunto),
              const Text(
                "Escribe el barrio o toca el mapa para elegir tu destino. Mantén presionado el mapa para cambiar tu punto de partida.",
                style: TextStyle(fontSize: 11, color: Colors.grey),
              ),
              const SizedBox(height: 10),
              const Text(
                "Destinos frecuentes:",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  ActionChip(
                    label: const Text("Cabí"),
                    onPressed: () => _seleccionarFrecuente("Cabí"),
                  ),
                  ActionChip(
                    label: const Text("Terminal"),
                    onPressed: () => _seleccionarFrecuente("Terminal de Transportes"),
                  ),
                  ActionChip(
                    label: const Text("Aeropuerto"),
                    onPressed: () => _seleccionarFrecuente("Aeropuerto El Caraño"),
                  ),
                  ActionChip(
                    label: const Text("SENA"),
                    onPressed: () => _seleccionarFrecuente("SENA Quibdó"),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text("Método de Pago:", style: TextStyle(fontWeight: FontWeight.bold)),
                  DropdownButton<String>(
                    value: _metodoPago,
                    items: <String>['Efectivo', 'Nequi', 'Daviplata'].map((String value) {
                      return DropdownMenuItem<String>(
                        value: value,
                        child: Text(value),
                      );
                    }).toList(),
                    onChanged: (newValue) {
                      setState(() {
                        _metodoPago = newValue!;
                      });
                    },
                  ),
                ],
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MyApp.azulPrincipal,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  onPressed: _enviandoSolicitud ? null : _solicitarCarrera,
                  child: _enviandoSolicitud
                      ? const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                        )
                      : const Text(
                          "Solicitar Viaje",
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                ),
              ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
  }

  /// La tarjeta flotante en la esquina de arriba a la izquierda (debajo del botón del menú).
  Widget _tarjetaFlotante(Viaje? viajeActivo, LatLng? destinoPunto) {
    final anchoPantalla = MediaQuery.of(context).size.width;
    final ancho = math.max(240.0, math.min(360.0, anchoPantalla - 96));

    return Positioned(
      top: MediaQuery.of(context).padding.top + 64,
      left: 16,
      width: ancho,
      child: Material(
        elevation: 8,
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSize(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeInOut,
                alignment: Alignment.topCenter,
                child: _panelAbierto
                    ? _contenidoPanelAbierto(viajeActivo, destinoPunto)
                    : _contenidoPanelCerrado(viajeActivo, destinoPunto),
              ),
              _manijaPanel(),
            ],
          ),
        ),
      ),
    );
  }

  /// Cinta de abajo: estado del GPS o cuántas motos hay cerca.
  Widget _cintaInferior() {
    final Widget contenido = _cargandoUbicacion
        ? const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 8),
              Text("Buscando tu ubicación…", style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
            ],
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.two_wheeler, size: 18, color: MyApp.azulPrincipal),
              const SizedBox(width: 6),
              Text(
                "${_motos.length} motos cerca de ti",
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
              ),
            ],
          );

    return Positioned(
      bottom: MediaQuery.of(context).padding.bottom + 28,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 6)],
              ),
              child: contenido,
            ),
          ],
        ),
      ),
    );
  }

  // El stream se crea UNA sola vez (no dentro de build) para evitar parpadeos.
  late final Stream<Viaje?> _activoStream =
      ViajesFirebase.activoDePasajeroStream(widget.usuario.usuario);

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Viaje?>(
      stream: _activoStream,
      builder: (context, snapshotViaje) {
        final viajeActivo = snapshotViaje.data;
        final destinoPunto = _destinoPunto;

        return _buildScaffold(context, viajeActivo, destinoPunto);
      },
    );
  }

  Widget _buildScaffold(BuildContext context, Viaje? viajeActivo, LatLng? destinoPunto) {
    return Scaffold(
      key: _scaffoldKey,
      drawer: Drawer(
        child: Column(
          children: [
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 26,
                      backgroundColor: Colors.grey.shade200,
                      child: const Icon(Icons.face, size: 36, color: Colors.grey),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        widget.usuario.nombre,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                      ),
                    ),
                    const Icon(Icons.chevron_right, color: Colors.grey),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView(
                padding: EdgeInsets.zero,
                children: [
                  _drawerTile(Icons.directions_car_outlined, "Ciudad"),
                  _drawerTile(Icons.history, "Historial de solicitudes", onTap: () {
                    Navigator.pop(context);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (context) => HistorialScreen(usuario: widget.usuario),
                      ),
                    ).then((_) {
                      if (mounted) setState(() {});
                    });
                  }),
                  _drawerTile(Icons.public, "Ciudad a Ciudad"),
                  _drawerTile(Icons.bookmark_border, "Mis direcciones"),
                  _drawerTile(Icons.notifications_none, "Notificaciones"),
                  _drawerTile(Icons.verified_user_outlined, "Seguridad"),
                  _drawerTile(Icons.settings_outlined, "Configuración"),
                  const Divider(),
                  _drawerTile(Icons.logout, "Cerrar sesión", onTap: _cerrarSesion),
                ],
              ),
            ),
          ],
        ),
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: _centroQuibdo,
                initialZoom: _zoomInicial,
                minZoom: _zoomMin,
                maxZoom: _zoomMax,
                interactionOptions: InteractionOptions(
                  flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                ),
                onTap: (tapPosition, punto) => _elegirDestinoEnMapa(punto),
                onLongPress: (tapPosition, punto) => _moverMiUbicacion(punto),
              ),
              children: [
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.example.rapxi',
                ),
                PolylineLayer(
                  polylines: [
                    if (destinoPunto != null && _rutaPuntos.length >= 2)
                      Polyline(
                        points: _rutaPuntos,
                        strokeWidth: 9,
                        color: Colors.white,
                      ),
                    if (destinoPunto != null && _rutaPuntos.length >= 2)
                      Polyline(
                        points: _rutaPuntos,
                        strokeWidth: 5,
                        color: MyApp.azulPrincipal,
                      ),
                  ],
                ),
                MarkerLayer(
                  markers: [
                    for (final moto in _motos)
                      Marker(
                        point: moto.punto,
                        width: 70,
                        height: 60,
                        child: _buildMotoPin(moto.etiqueta),
                      ),
                    if (destinoPunto != null)
                      Marker(
                        point: destinoPunto,
                        width: 150,
                        height: 96,
                        alignment: Alignment.topCenter,
                        child: _marcadorDestino(_destinoController.text),
                      ),
                    Marker(
                      point: _miUbicacion,
                      width: 22,
                      height: 22,
                      child: Container(
                        decoration: BoxDecoration(
                          color: MyApp.azulPrincipal,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 3),
                          boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          // Botón del menú (arriba a la izquierda)
          Positioned(
            top: MediaQuery.of(context).padding.top + 8,
            left: 16,
            child: Material(
              elevation: 4,
              shape: const CircleBorder(),
              color: Colors.white,
              child: IconButton(
                icon: const Icon(Icons.menu, color: Colors.black87),
                onPressed: () => _scaffoldKey.currentState?.openDrawer(),
              ),
            ),
          ),
          // Tarjeta flotante "¿A dónde vas?" (arriba a la izquierda)
          _tarjetaFlotante(viajeActivo, destinoPunto),
          // Botones del mapa (arriba a la derecha)
          Positioned(
            top: MediaQuery.of(context).padding.top + 8,
            right: 16,
            child: Column(
              children: [
                _botonMapa(Icons.add, "Acercar", () => _zoom(1)),
                const SizedBox(height: 8),
                _botonMapa(Icons.remove, "Alejar", () => _zoom(-1)),
                const SizedBox(height: 8),
                _botonMapa(Icons.my_location, "Centrar en mi ubicación", _centrarEnMiUbicacion),
                if (destinoPunto != null && _rutaPuntos.length >= 2) ...[
                  const SizedBox(height: 8),
                  _botonMapa(Icons.route, "Ver toda la ruta", () => _encuadrarRuta(_rutaPuntos)),
                ],
              ],
            ),
          ),
          // Cinta de abajo: GPS / motos cerca
          _cintaInferior(),
          // Créditos del mapa (abajo a la izquierda)
          Positioned(
            bottom: MediaQuery.of(context).padding.bottom + 6,
            left: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.white70,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                "© OpenStreetMap contributors · Rutas: OSRM",
                style: TextStyle(fontSize: 9),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------
// 7. HOME CONDUCTOR
// ----------------------------------------------------
class HomeConductor extends StatefulWidget {
  final UsuarioRegistrado usuario;
  const HomeConductor({super.key, required this.usuario});

  @override
  State<HomeConductor> createState() => _HomeConductorState();
}

class _HomeConductorState extends State<HomeConductor> {
  bool _disponible = true;

  StreamSubscription<List<Viaje>>? _subSolicitudes;
  final Set<String> _solicitudesVistas = {};
  bool _primeraCarga = true;

  @override
  void initState() {
    super.initState();
    // Escucha las solicitudes pendientes y avisa cuando llega una nueva.
    _subSolicitudes = ViajesFirebase.pendientesStream().listen((pendientes) {
      final nuevas = pendientes.where((v) => !_solicitudesVistas.contains(v.id)).toList();
      _solicitudesVistas
        ..clear()
        ..addAll(pendientes.map((v) => v.id));

      // La primera carga solo memoriza lo que ya había: no avisa por viajes viejos.
      if (_primeraCarga) {
        _primeraCarga = false;
        return;
      }
      if (!mounted || !_disponible || nuevas.isEmpty) return;

      final v = nuevas.first;
      final extra = nuevas.length > 1 ? "  (+${nuevas.length - 1} más)" : "";
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: MyApp.azulPrincipal,
          duration: const Duration(seconds: 6),
          content: Row(
            children: [
              const Icon(Icons.two_wheeler, color: Colors.white),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  "¡Nueva solicitud a ${v.destino} · ${v.textoPrecio}!$extra",
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        ),
      );
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _subSolicitudes?.cancel();
    super.dispose();
  }

  void _cerrarSesion() {
    AuthFirebase.cerrarSesion();
    mostrarSnack(context, "Has cerrado sesión correctamente.", color: Colors.blueGrey);
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const Portada()),
      (route) => false,
    );
  }

  void _abrirDetalle(Viaje viaje) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => DetalleViajeScreen(viaje: viaje, usuario: widget.usuario),
      ),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  Future<bool> _tieneViajeActivo() async {
    final activo = await ViajesFirebase.activoDeConductorStream(widget.usuario.usuario).first;
    return activo != null;
  }

  Future<void> _aceptar(Viaje viaje) async {
    if (await _tieneViajeActivo()) {
      if (!mounted) return;
      mostrarSnack(
        context,
        "Ya tienes un viaje en curso. Termínalo antes de aceptar otro.",
        esError: true,
      );
      return;
    }

    if (viaje.estado != EstadoViaje.pendiente) {
      if (!mounted) return;
      mostrarSnack(context, "Esta solicitud ya no está disponible.", esError: true);
      setState(() {});
      return;
    }

    try {
      await ViajesFirebase.aceptar(viaje, widget.usuario);
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo aceptar el viaje: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, "Viaje aceptado. Coordina el punto de encuentro con el pasajero.");
    _abrirDetalle(viaje);
  }

  Future<void> _contraofertar(Viaje viaje) async {
    if (await _tieneViajeActivo()) {
      if (!mounted) return;
      mostrarSnack(
        context,
        "Ya tienes un viaje en curso. Termínalo antes de aceptar otro.",
        esError: true,
      );
      return;
    }

    final monto = await pedirMonto(
      context,
      titulo: viaje.precio == null ? "Propón un precio" : "Tu contraoferta",
      inicial: viaje.precio,
    );

    if (monto == null || !mounted) return;

    if (viaje.estado != EstadoViaje.pendiente) {
      mostrarSnack(context, "Esta solicitud ya no está disponible.", esError: true);
      setState(() {});
      return;
    }

    if (monto == viaje.precio) {
      await _aceptar(viaje);
      return;
    }

    try {
      await ViajesFirebase.contraofertar(viaje, widget.usuario, monto);
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo enviar la contraoferta: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, "Contraoferta enviada. Esperando la respuesta del pasajero.");
    _abrirDetalle(viaje);
  }

  Widget _statBlanco(IconData icono, String valor, String etiqueta) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.white24,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Icon(icono, color: Colors.white),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    valor,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    etiqueta,
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panelEstadisticas(List<Viaje> historial) {
    final completadosList = historial.where((v) => v.estado == EstadoViaje.finalizado).toList();
    final ahora = DateTime.now();
    final ganadoHoy = completadosList
        .where((v) =>
            v.fechaFin != null &&
            v.fechaFin!.year == ahora.year &&
            v.fechaFin!.month == ahora.month &&
            v.fechaFin!.day == ahora.day)
        .fold<int>(0, (total, v) => total + (v.precio ?? 0));
    final completados = completadosList.length;
    final notas = completadosList.map((v) => v.calificacion).whereType<int>().toList();
    final promedio = notas.isEmpty ? null : notas.reduce((a, b) => a + b) / notas.length;
    final cantidadNotas = notas.length;
    final primerNombre = widget.usuario.nombre.split(' ').first;

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [MyApp.azulPrincipal, MyApp.azulOscuro],
        ),
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(color: Colors.black26, blurRadius: 12, offset: Offset(0, 6)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  "Hola, $primerNombre 👋",
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle,
                      size: 10,
                      color: _disponible ? MyApp.verdeConductor : Colors.grey,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _disponible ? "Disponible" : "Desconectado",
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Text("Ganado hoy", style: TextStyle(color: Colors.white70, fontSize: 13)),
          Text(
            formatearPrecio(ganadoHoy),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 36,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              _statBlanco(Icons.check_circle_outline, "$completados", "Viajes completados"),
              const SizedBox(width: 12),
              _statBlanco(
                Icons.star_rounded,
                promedio == null ? "—" : promedio.toStringAsFixed(1),
                "Calificación ($cantidadNotas)",
              ),
            ],
          ),
        ],
      ),
    );
  }

  // Los streams se crean UNA sola vez. Si se crearan dentro de build(), cada
  // rebuild abriría una conexión nueva y la lista parpadearía.
  late final Stream<List<Viaje>> _historialStream =
      ViajesFirebase.historialDeStream(widget.usuario);
  late final Stream<List<Viaje>> _pendientesStream = ViajesFirebase.pendientesStream();
  List<Viaje> _ultimasPendientes = const [];
  DateTime? _ultimaRevision;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<Viaje>>(
      stream: _historialStream,
      builder: (context, snapshotHistorial) {
        final historial = snapshotHistorial.data ?? const <Viaje>[];
        final viajeActivo = historial.firstWhereOrNull(
          (v) => v.estado == EstadoViaje.aceptado || v.estado == EstadoViaje.contraoferta,
        );

        return StreamBuilder<List<Viaje>>(
          stream: _pendientesStream,
          builder: (context, snapshotPendientes) {
            // Si una consulta falla, se conserva la última lista buena (la
            // solicitud no desaparece de la pantalla) y se muestra el error.
            if (snapshotPendientes.hasData &&
                !identical(snapshotPendientes.data, _ultimasPendientes)) {
              _ultimasPendientes = snapshotPendientes.data!;
              _ultimaRevision = DateTime.now();
            }
            return _buildScaffold(
              context,
              historial,
              viajeActivo,
              _ultimasPendientes,
              errorPendientes:
                  snapshotPendientes.hasError ? snapshotPendientes.error.toString() : null,
              cargandoPendientes: !snapshotPendientes.hasData && !snapshotPendientes.hasError,
            );
          },
        );
      },
    );
  }

  Widget _buildScaffold(
    BuildContext context,
    List<Viaje> historial,
    Viaje? viajeActivo,
    List<Viaje> pendientes, {
    String? errorPendientes,
    bool cargandoPendientes = false,
  }) {
    return Scaffold(
      appBar: AppBar(
        title: Text("Conductor: ${widget.usuario.nombre}"),
        backgroundColor: MyApp.azulPrincipal,
        foregroundColor: Colors.white,
        actions: [
          Switch(
            value: _disponible,
            activeTrackColor: MyApp.verdeConductor,
            onChanged: (val) {
              setState(() {
                _disponible = val;
              });
            },
          ),
          IconButton(
            icon: const Icon(Icons.history),
            tooltip: "Historial de viajes",
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) => HistorialScreen(usuario: widget.usuario),
                ),
              ).then((_) {
                if (mounted) setState(() {});
              });
            },
          ),
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: "Cerrar sesión",
            onPressed: _cerrarSesion,
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _panelEstadisticas(historial),
              const SizedBox(height: 20),
              if (viajeActivo != null) ...[
                Text(
                  viajeActivo.estado == EstadoViaje.contraoferta ? "Tu contraoferta:" : "Tu viaje en curso:",
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                _viajeActivoCard(viajeActivo),
                const SizedBox(height: 20),
              ],
              if (!_disponible)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Text(
                    "Estás desconectado. Cambia el interruptor para recibir solicitudes.",
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 16, color: Colors.grey),
                  ),
                )
              else ...[
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        "Solicitudes cercanas:",
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => setState(() {}),
                      icon: const Icon(Icons.refresh),
                      label: const Text("Actualizar"),
                    ),
                  ],
                ),
                Text(
                  _ultimaRevision == null
                      ? "Revisando solicitudes... (v4)"
                      : "Última revisión ${_ultimaRevision.toString().substring(11, 19)} · solicitudes encontradas: ${pendientes.length} · v4",
                  style: const TextStyle(fontSize: 11, color: Colors.grey),
                ),
                const SizedBox(height: 12),
                if (errorPendientes != null)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.red.shade50,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.red.shade200),
                    ),
                    child: SelectableText(
                      "No se pudieron actualizar las solicitudes (se reintenta solo):\n$errorPendientes",
                      style: TextStyle(color: Colors.red.shade900, fontSize: 12),
                    ),
                  ),
                if (cargandoPendientes && pendientes.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (pendientes.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Text(
                      "No hay solicitudes por ahora. Cuando un pasajero pida un viaje aparecerá aquí.",
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 15, color: Colors.grey),
                    ),
                  )
                else
                  ...pendientes.map(_solicitudCard),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _viajeActivoCard(Viaje viaje) {
    return Card(
      color: const Color(0xFFE8F0FC),
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              "Pasajero: ${viaje.pasajeroNombre}",
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            const SizedBox(height: 6),
            Text("Destino: ${viaje.destino}"),
            Text("Valor: ${viaje.textoPrecio}  ·  Pago: ${viaje.metodoPago}"),
            if (viaje.estado == EstadoViaje.contraoferta && viaje.contraoferta != null) ...[
              const SizedBox(height: 6),
              Text(
                "Tu propuesta: ${formatearPrecio(viaje.contraoferta!)} · esperando respuesta del pasajero",
                style: const TextStyle(color: Colors.purple, fontWeight: FontWeight.bold),
              ),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: MyApp.azulPrincipal,
                  foregroundColor: Colors.white,
                ),
                onPressed: () => _abrirDetalle(viaje),
                child: const Text("Ver viaje"),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _solicitudCard(Viaje viaje) {
    final km = viaje.kmRuta;
    final tienePrecio = viaje.precio != null;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    viaje.pasajeroNombre,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  viaje.textoPrecio,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Colors.green),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text("Destino: ${viaje.destino}", style: const TextStyle(color: Colors.black87)),
            if (km != null)
              Text(
                "Distancia: ${km.toStringAsFixed(1)} km aprox.  ·  ≈ ${Tarifas.minutos(km)} min",
                style: const TextStyle(color: Colors.black87, fontSize: 13),
              ),
            Text("Pago: ${viaje.metodoPago}", style: const TextStyle(color: Colors.grey, fontSize: 12)),
            Text(
              "Solicitado: ${formatearFecha(viaje.fecha)}",
              style: const TextStyle(color: Colors.grey, fontSize: 12),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: MyApp.azulPrincipal,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: () {
                      if (tienePrecio) {
                        _aceptar(viaje);
                      } else {
                        _contraofertar(viaje);
                      }
                    },
                    child: Text(tienePrecio ? "Aceptar ${viaje.textoPrecio}" : "Proponer precio"),
                  ),
                ),
                if (tienePrecio) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => _contraofertar(viaje),
                      child: const Text("Contraofertar"),
                    ),
                  ),
                ],
              ],
            )
          ],
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 8. DETALLE DEL VIAJE
// ----------------------------------------------------
class DetalleViajeScreen extends StatefulWidget {
  final Viaje viaje;
  final UsuarioRegistrado usuario;

  const DetalleViajeScreen({super.key, required this.viaje, required this.usuario});

  @override
  State<DetalleViajeScreen> createState() => _DetalleViajeScreenState();
}

class _DetalleViajeScreenState extends State<DetalleViajeScreen> {
  int _estrellas = 0;
  Timer? _reloj;
  StreamSubscription<Viaje?>? _sub;

  late Viaje _v = widget.viaje;
  bool get _esPasajero => widget.usuario.rol == "Pasajero";

  // Rutas por las calles (OSRM) para dibujar la línea y mover la moto.
  RutaCalculada? _rutaLlegada;
  RutaCalculada? _rutaViajeCalculada;
  String _claveRutas = "";

  void _aplicarRutas(Viaje v) {
    v.rutaLlegada = _rutaLlegada?.puntos;
    v.kmLlegadaReal = _rutaLlegada?.km;
    v.rutaViaje = _rutaViajeCalculada?.puntos;
    v.kmViajeReal = _rutaViajeCalculada?.km;
  }

  /// Calcula (una sola vez por viaje) la ruta del pasajero al destino y, si ya
  /// hay moto, la de la moto hasta el pasajero. Si falla, se queda la línea recta.
  Future<void> _cargarRutas() async {
    final v = _v;
    final destino = v.destinoPunto;
    final inicio = v.motoInicio;
    final clave = "${v.origen.latitude},${v.origen.longitude}|"
        "${destino?.latitude},${destino?.longitude}|"
        "${inicio?.latitude},${inicio?.longitude}";
    if (clave == _claveRutas) return;
    _claveRutas = clave;

    final rViaje = destino == null ? null : await ServicioRutas.calcular(v.origen, destino);
    final rLlegada = inicio == null ? null : await ServicioRutas.calcular(inicio, v.origen);
    if (!mounted || clave != _claveRutas) return;

    setState(() {
      _rutaViajeCalculada = rViaje;
      _rutaLlegada = rLlegada;
      _aplicarRutas(_v);
    });
  }

  @override
  void initState() {
    super.initState();
    _cargarRutas();
    // Redibuja cada segundo para animar la moto (posicionMoto/fase son cálculos locales por tiempo).
    _reloj = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _v.estado == EstadoViaje.aceptado) {
        setState(() {});
      }
    });
    // Consulta el viaje cada 2 segundos: si la otra persona cancela, contraoferta
    // o finaliza el viaje, esta pantalla se actualiza sola.
    _sub = ViajesFirebase.viajeStream(widget.viaje.id).listen((viaje) {
      if (mounted && viaje != null) {
        setState(() {
          _aplicarRutas(viaje);
          _v = viaje;
        });
        _cargarRutas();
      }
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _reloj?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  /// Vuelve a leer el viaje al instante (después de una acción propia), sin
  /// esperar a la siguiente consulta automática.
  Future<void> _refrescar() async {
    try {
      final viaje = await ViajesFirebase.leerViaje(_v.id);
      if (mounted && viaje != null) {
        setState(() {
          _aplicarRutas(viaje);
          _v = viaje;
        });
        _cargarRutas();
      }
    } catch (_) {}
  }

  void _abrirChat() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ChatPrivadoScreen(viaje: _v, rolUsuario: widget.usuario.rol),
      ),
    );
  }

  Future<void> _cancelar() async {
    final confirmar = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("Cancelar viaje"),
        content: const Text("¿Seguro que quieres cancelar este viaje?"),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text("No"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text("Sí, cancelar"),
          ),
        ],
      ),
    );

    if (confirmar == true && mounted) {
      try {
        await ViajesFirebase.cancelar(_v, widget.usuario.rol);
        await _refrescar();
      } catch (e) {
        if (!mounted) return;
        mostrarSnack(context, "No se pudo cancelar: $e", esError: true);
        return;
      }
      if (!mounted) return;
      mostrarSnack(context, "Viaje cancelado.", color: Colors.blueGrey);
    }
  }

  Future<void> _finalizar() async {
    try {
      await ViajesFirebase.finalizar(_v);
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo finalizar: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, "Viaje finalizado. ¡Buen trabajo!");
  }

  Future<void> _aceptarContraoferta() async {
    try {
      await ViajesFirebase.aceptarContraoferta(_v);
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo aceptar la contraoferta: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, "Contraoferta aceptada. ¡Tu conductor va en camino!");
  }

  Future<void> _rechazarContraoferta() async {
    try {
      await ViajesFirebase.rechazarContraoferta(_v);
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo rechazar la contraoferta: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(
      context,
      "Contraoferta rechazada. Tu solicitud vuelve a estar disponible.",
      color: Colors.blueGrey,
    );
  }

  Future<void> _retirarContraoferta() async {
    try {
      await ViajesFirebase.retirarContraoferta(_v);
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo retirar la contraoferta: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, "Contraoferta retirada.", color: Colors.blueGrey);
  }

  Future<void> _pagarEnLinea() async {
    final precio = _v.precio;
    if (precio == null || precio <= 0) {
      mostrarSnack(context, "Este viaje no tiene un valor definido para cobrar.", esError: true);
      return;
    }
    if (!PagosWompi.configurado) {
      mostrarSnack(
        context,
        "Falta pegar el secreto de integridad de Wompi (modo pruebas) en el código.",
        esError: true,
      );
      return;
    }

    final referencia = PagosWompi.crearReferencia(_v.id);
    try {
      await ViajesFirebase.iniciarPago(_v.id, referencia);
      final abierto = await launchUrl(
        PagosWompi.urlCheckout(referencia: referencia, pesos: precio),
        mode: LaunchMode.externalApplication,
      );
      if (!abierto && mounted) {
        mostrarSnack(
          context,
          "No se pudo abrir la pasarela de pagos. Permite las ventanas emergentes e inténtalo de nuevo.",
          esError: true,
        );
      }
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo iniciar el pago: $e", esError: true);
    }
  }

  Future<void> _confirmarPagoManual() async {
    final confirmar = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("Confirmar pago manualmente"),
        content: const Text(
          "Úsalo solo en modo pruebas, si ya hiciste el pago en Wompi y la app no lo detectó sola. ¿Marcar el viaje como pagado?",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text("Cancelar"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text("Sí, ya pagué"),
          ),
        ],
      ),
    );
    if (confirmar != true) return;

    try {
      await ViajesFirebase.registrarPago(_v.id, estado: 'pagado_manual', transaccion: 'manual');
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo guardar el pago: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(
      context,
      "Viaje marcado como pagado (confirmación manual, modo pruebas).",
      color: Colors.blueGrey,
    );
  }

  Future<void> _enviarCalificacion() async {
    if (_estrellas == 0) {
      mostrarSnack(context, "Selecciona de 1 a 5 estrellas.", esError: true);
      return;
    }
    try {
      await ViajesFirebase.calificar(_v, _estrellas);
      await _refrescar();
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo enviar la calificación: $e", esError: true);
      return;
    }
    if (!mounted) return;
    mostrarSnack(context, "¡Gracias por calificar tu viaje!");
  }

  void _emergencia() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.red),
            SizedBox(width: 8),
            Text("Emergencia"),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text("Si estás en peligro, llama ahora a la línea de emergencias:"),
            const SizedBox(height: 12),
            const Center(
              child: Text(
                "123",
                style: TextStyle(fontSize: 48, fontWeight: FontWeight.w900, color: Colors.red),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              "Placa de la moto: ${_v.placaConductor ?? '-'}",
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            Text("Conductor: ${_v.conductorNombre ?? '-'}"),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("Cerrar"),
          ),
        ],
      ),
    );
  }

  Future<void> _compartirViaje() async {
    final v = _v;
    final texto = "Voy en Rapxi 🛵\n"
        "Destino: ${v.destino}\n"
        "Conductor: ${v.conductorNombre ?? '-'}\n"
        "Moto: ${v.modeloConductor ?? '-'} · Placa ${v.placaConductor ?? '-'}";
    await Clipboard.setData(ClipboardData(text: texto));
    if (!mounted) return;
    mostrarSnack(
      context,
      "Datos del viaje copiados. Pégalos en WhatsApp para compartirlos.",
      color: Colors.blueGrey,
    );
  }

  Widget _fila(IconData icono, String titulo, String valor) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icono, size: 20, color: Colors.black54),
          const SizedBox(width: 10),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: "$titulo: ", style: const TextStyle(fontWeight: FontWeight.bold)),
                  TextSpan(text: valor),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _boton(
    String texto,
    VoidCallback onPressed, {
    Color color = MyApp.azulPrincipal,
    bool contorno = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: SizedBox(
        width: double.infinity,
        height: 50,
        child: contorno
            ? OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: color,
                  side: BorderSide(color: color),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
                onPressed: onPressed,
                child: Text(texto, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              )
            : ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: color,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
                onPressed: onPressed,
                child: Text(texto, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              ),
      ),
    );
  }

  Widget _botonPequeno(IconData icono, String texto, Color color, VoidCallback onPressed) {
    return Expanded(
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          foregroundColor: color,
          side: BorderSide(color: color),
          minimumSize: const Size(0, 46),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
        onPressed: onPressed,
        icon: Icon(icono, size: 18),
        label: Text(texto, style: const TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _marcadorMoto() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black87,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
        boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 4)],
      ),
      child: const Icon(Icons.two_wheeler, color: Colors.white, size: 20),
    );
  }

  Widget _marcadorFlechaAzul() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: const BoxDecoration(
            color: MyApp.azulPrincipal,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(color: Colors.black38, blurRadius: 6, offset: Offset(0, 3)),
            ],
          ),
          child: const Icon(
            Icons.navigation_rounded,
            color: Colors.white,
            size: 24,
          ),
        ),
        const Icon(
          Icons.arrow_drop_down_rounded,
          color: MyApp.azulPrincipal,
          size: 22,
        ),
      ],
    );
  }

  Widget _mapaViaje() {
    final v = _v;
    final enCurso = v.estado == EstadoViaje.aceptado;
    final destino = v.destinoPunto;
    final motoInicio = enCurso ? v.motoInicio : null;
    final moto = enCurso ? v.posicionMoto : null;

    final puntosVista = <LatLng>[
      v.origen,
      if (destino != null) destino,
      if (motoInicio != null) motoInicio,
    ];

    // Ruta por las calles; si aún no llega (o falló), línea recta como respaldo.
    final List<LatLng> lineaViaje =
        v.rutaViaje ?? (destino != null ? [v.origen, destino] : const <LatLng>[]);
    final List<LatLng> lineaLlegada = (enCurso && motoInicio != null && v.fase == FaseMoto.alPasajero)
        ? (v.rutaLlegada ?? [motoInicio, v.origen])
        : const <LatLng>[];

    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        height: 280,
        child: Stack(
          children: [
            FlutterMap(
              key: ValueKey("${v.id}-${v.estado.index}"),
              options: MapOptions(
                initialCenter: centroDePuntos(puntosVista),
                initialZoom: zoomParaPuntos(puntosVista),
                minZoom: 10,
                maxZoom: 18,
                interactionOptions: InteractionOptions(
                  flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                ),
              ),
              children: [
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.example.rapxi',
                ),
                PolylineLayer(
                  polylines: [
                    if (lineaLlegada.length >= 2)
                      Polyline(
                        points: lineaLlegada,
                        strokeWidth: 7,
                        color: Colors.white,
                      ),
                    if (lineaLlegada.length >= 2)
                      Polyline(
                        points: lineaLlegada,
                        strokeWidth: 3,
                        color: Colors.blueGrey,
                      ),
                    if (lineaViaje.length >= 2)
                      Polyline(
                        points: lineaViaje,
                        strokeWidth: 9,
                        color: Colors.white,
                      ),
                    if (lineaViaje.length >= 2)
                      Polyline(
                        points: lineaViaje,
                        strokeWidth: 5,
                        color: MyApp.azulPrincipal,
                      ),
                  ],
                ),
                MarkerLayer(
                  markers: [
                    Marker(
                      point: v.origen,
                      width: 22,
                      height: 22,
                      child: Container(
                        decoration: BoxDecoration(
                          color: MyApp.azulPrincipal,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 3),
                          boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)],
                        ),
                      ),
                    ),
                    if (destino != null)
                      Marker(
                        point: destino,
                        width: 50,
                        height: 60,
                        alignment: Alignment.topCenter,
                        child: _marcadorFlechaAzul(),
                      ),
                    if (moto != null)
                      Marker(
                        point: moto,
                        width: 38,
                        height: 38,
                        child: _marcadorMoto(),
                      ),
                  ],
                ),
              ],
            ),
            Positioned(
              left: 8,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.white70,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text("© OpenStreetMap contributors", style: TextStyle(fontSize: 9)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tarjetaProgreso() {
    final v = _v;
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.two_wheeler, color: MyApp.azulPrincipal),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    v.textoProgreso(paraPasajero: _esPasajero),
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                value: v.progresoTotal,
                minHeight: 8,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tarjetaContraoferta() {
    final v = _v;
    final oferta = v.contraoferta;
    if (oferta == null) return const SizedBox.shrink();

    return Card(
      color: const Color(0xFFF4ECFF),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Text(
              "${v.conductorNombre ?? 'Un conductor'} te propone",
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              formatearPrecio(oferta),
              style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: Colors.purple),
            ),
            Text("Tu oferta: ${v.textoPrecio}", style: const TextStyle(color: Colors.grey)),
            const SizedBox(height: 14),
            _boton("Aceptar ${formatearPrecio(oferta)}", _aceptarContraoferta, color: Colors.green),
            _boton(
              "Rechazar y seguir buscando",
              _rechazarContraoferta,
              color: Colors.orange,
              contorno: true,
            ),
          ],
        ),
      ),
    );
  }

  Widget _tarjetaEsperandoRespuesta() {
    final oferta = _v.contraoferta;
    return Card(
      color: const Color(0xFFF4ECFF),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            const Text(
              "Esperando respuesta del pasajero",
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              oferta == null ? "" : "Tu propuesta: ${formatearPrecio(oferta)}",
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.purple),
            ),
            const SizedBox(height: 4),
            Text("Precio del pasajero: ${_v.textoPrecio}", style: const TextStyle(color: Colors.grey)),
          ],
        ),
      ),
    );
  }

  Widget _seccionPago() {
    final v = _v;
    final estado = v.pagoEstado;
    final pagado = estado == 'pagado' || estado == 'pagado_manual';
    final verificado = estado == 'pagado';

    if (pagado) {
      return Card(
        color: const Color(0xFFE8F6EE),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Icon(Icons.check_circle, color: Color(0xFF2E9E5B), size: 32),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _esPasajero ? "Viaje pagado en línea" : "Pago en línea recibido",
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      verificado
                          ? "Verificado con Wompi · ${v.textoPrecio}"
                          : "Confirmado manualmente (modo pruebas) · ${v.textoPrecio}",
                      style: const TextStyle(fontSize: 12.5, color: Colors.black54),
                    ),
                    if (!_esPasajero)
                      const Text(
                        "No tienes que cobrar en efectivo.",
                        style: TextStyle(fontSize: 12.5, color: Colors.black54),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (!_esPasajero) {
      return Card(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Icon(Icons.hourglass_top, color: Colors.orange, size: 30),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      "Pago en línea pendiente",
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      "El pasajero aún no ha pagado ${v.textoPrecio}.",
                      style: const TextStyle(fontSize: 12.5, color: Colors.black54),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              "Pago del viaje",
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text("Total a pagar: ${v.textoPrecio}", style: const TextStyle(fontSize: 15)),
            if (PagosWompi.modoPruebas)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  "Modo pruebas: no se cobra dinero real.",
                  style: TextStyle(fontSize: 12.5, color: Colors.black54),
                ),
              ),
            if (estado == 'rechazado')
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  "El último intento de pago fue rechazado. Puedes intentarlo de nuevo.",
                  style: TextStyle(fontSize: 12.5, color: Colors.redAccent),
                ),
              ),
            const SizedBox(height: 12),
            _boton(
              PagosWompi.modoPruebas ? "Pagar en línea (modo pruebas)" : "Pagar en línea",
              _pagarEnLinea,
              color: Colors.purple,
            ),
            if (PagosWompi.modoPruebas) ...[
              const Text(
                "Datos de prueba en Wompi: Nequi 3991111111 o tarjeta 4242 4242 4242 4242 (cualquier fecha futura y CVC de 3 dígitos).",
                style: TextStyle(fontSize: 12, color: Colors.black54),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _confirmarPagoManual,
                  child: const Text("Ya pagué (confirmar manualmente)"),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _seccionCalificacion() {
    final v = _v;

    if (_esPasajero) {
      if (v.calificacion == null) {
        return Card(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                const Text(
                  "¿Cómo fue tu viaje?",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                Estrellas(
                  valor: _estrellas,
                  size: 40,
                  onChanged: (n) => setState(() => _estrellas = n),
                ),
                const SizedBox(height: 16),
                _boton("Enviar calificación", _enviarCalificacion),
              ],
            ),
          ),
        );
      }
      return Card(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              const Text("Tu calificación", style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              Estrellas(valor: v.calificacion!, size: 32),
            ],
          ),
        ),
      );
    }

    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            const Text("Calificación del pasajero", style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (v.calificacion != null)
              Estrellas(valor: v.calificacion!, size: 32)
            else
              const Text(
                "El pasajero aún no ha calificado este viaje.",
                style: TextStyle(color: Colors.grey),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = _v;
    final km = v.kmRuta;

    return Scaffold(
      appBar: AppBar(
        title: Text("Viaje #${v.id}"),
        backgroundColor: MyApp.azulPrincipal,
        foregroundColor: Colors.white,
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: v.colorEstado,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    Icon(v.iconoEstado, color: Colors.white),
                    const SizedBox(width: 10),
                    Text(
                      v.textoEstado,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              _mapaViaje(),
              const SizedBox(height: 12),
              if (v.estado == EstadoViaje.aceptado) ...[
                _tarjetaProgreso(),
                const SizedBox(height: 12),
              ],
              if (v.estado == EstadoViaje.contraoferta) ...[
                if (_esPasajero) _tarjetaContraoferta() else _tarjetaEsperandoRespuesta(),
                const SizedBox(height: 12),
              ],
              Card(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _fila(Icons.location_on, "Destino", v.destino),
                      _fila(Icons.calendar_today, "Solicitado", formatearFecha(v.fecha)),
                      if (km != null) ...[
                        _fila(Icons.straighten, "Distancia", "${km.toStringAsFixed(1)} km aprox."),
                        _fila(Icons.schedule, "Tiempo", "≈ ${Tarifas.minutos(km)} min"),
                      ],
                      _fila(Icons.attach_money, "Valor", v.textoPrecio),
                      _fila(Icons.payment, "Pago", v.metodoPago),
                      const Divider(),
                      if (_esPasajero) ...[
                        if (v.conductorNombre != null) ...[
                          _fila(Icons.two_wheeler, "Conductor", v.conductorNombre!),
                          _fila(
                            Icons.badge_outlined,
                            "Moto",
                            "${v.modeloConductor ?? '-'}  ·  Placa ${v.placaConductor ?? '-'}",
                          ),
                        ] else
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 6),
                            child: Text(
                              "Aún no hay conductor asignado. Cuando alguno acepte tu solicitud aparecerá aquí.",
                              style: TextStyle(color: Colors.grey),
                            ),
                          ),
                      ] else
                        _fila(Icons.person, "Pasajero", v.pasajeroNombre),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              if (_esPasajero &&
                  (v.estado == EstadoViaje.pendiente || v.estado == EstadoViaje.contraoferta))
                _boton("Cancelar solicitud", _cancelar, color: Colors.red, contorno: true),

              if (!_esPasajero && v.estado == EstadoViaje.contraoferta)
                _boton("Retirar contraoferta", _retirarContraoferta, color: Colors.orange, contorno: true),

              if (v.estado == EstadoViaje.aceptado) ...[
                _boton(
                  _esPasajero ? "Abrir chat con el conductor" : "Abrir chat con el pasajero",
                  _abrirChat,
                ),
                if (_esPasajero)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(
                      children: [
                        _botonPequeno(Icons.warning_amber_rounded, "Emergencia", Colors.red, _emergencia),
                        const SizedBox(width: 10),
                        _botonPequeno(Icons.share, "Compartir viaje", MyApp.azulPrincipal, _compartirViaje),
                      ],
                    ),
                  ),
                if (!_esPasajero) _boton("Finalizar viaje", _finalizar, color: Colors.green),
                _boton("Cancelar viaje", _cancelar, color: Colors.red, contorno: true),
              ],

              if (v.estado == EstadoViaje.finalizado &&
                  v.metodoPago == PagosWompi.nombreMetodo) ...[
                _seccionPago(),
                const SizedBox(height: 12),
              ],
              if (v.estado == EstadoViaje.finalizado) _seccionCalificacion(),
            ],
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 8.5 PAGO EN LÍNEA CON WOMPI (MODO PRUEBAS)
// ----------------------------------------------------

/// Resultado de consultar una transacción en Wompi.
class ResultadoPago {
  final String idTransaccion;
  final String estado; // APPROVED, DECLINED, PENDING, VOIDED o ERROR
  final String referencia;
  final int centavos;

  const ResultadoPago({
    required this.idTransaccion,
    required this.estado,
    required this.referencia,
    required this.centavos,
  });
}

class PagosWompi {
  PagosWompi._();

  /// Nombre del método de pago que se elige al pedir el viaje.
  static const String nombreMetodo = "Pago en línea";

  /// Llave PÚBLICA de pruebas de Wompi (es pública, no pasa nada si se ve).
  static const String llavePublica = "pub_test_Q5y142823053644171243171815";

  /// ⚠️ SECRETO DE INTEGRIDAD de pruebas. Se saca del panel de Wompi, en
  /// "Desarrolladores > Secretos para integración técnica" (ambiente Sandbox).
  /// Pégalo aquí entre las comillas. Solo se usa en modo pruebas: en una app
  /// real esta firma se calcula en un servidor, nunca dentro de la app.
  static const String secretoIntegridad = "PEGA_AQUI_EL_SECRETO_DE_INTEGRIDAD_DE_PRUEBAS";

  static bool get configurado => !secretoIntegridad.startsWith("PEGA_AQUI");
  static bool get modoPruebas => llavePublica.startsWith("pub_test_");

  static String get _api =>
      modoPruebas ? "https://sandbox.wompi.co/v1" : "https://production.wompi.co/v1";

  /// true cuando la app corre en el navegador (Chrome).
  static bool get _esWeb => Uri.base.scheme == 'http' || Uri.base.scheme == 'https';

  /// Referencia única por intento de pago: RPX-<id del viaje>-<hora>.
  static String crearReferencia(String viajeId) =>
      "RPX-$viajeId-${DateTime.now().millisecondsSinceEpoch}";

  /// Firma de integridad: SHA256 de "<Referencia><Monto en centavos><Moneda><Secreto>".
  static String firma(String referencia, int centavos) {
    final cadena = "$referencia${centavos}COP$secretoIntegridad";
    return sha256.convert(utf8.encode(cadena)).toString();
  }

  /// Dirección del Web Checkout de Wompi con todos los datos del pago.
  static Uri urlCheckout({required String referencia, required int pesos}) {
    final centavos = pesos * 100;
    final parametros = <String, String>{
      'public-key': llavePublica,
      'currency': 'COP',
      'amount-in-cents': centavos.toString(),
      'reference': referencia,
      'signature:integrity': firma(referencia, centavos),
    };
    // En Chrome, Wompi devuelve a la persona a esta misma app con ?id=<transacción>.
    if (_esWeb) parametros['redirect-url'] = "${Uri.base.origin}/";
    return Uri.https('checkout.wompi.co', '/p/', parametros);
  }

  /// Pregunta a Wompi cómo quedó una transacción.
  static Future<ResultadoPago> consultar(String idTransaccion) async {
    final resp = await http
        .get(Uri.parse("$_api/transactions/$idTransaccion"))
        .timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      throw Exception("Wompi respondió con el código ${resp.statusCode}");
    }
    final cuerpo = jsonDecode(resp.body) as Map<String, dynamic>;
    final d = cuerpo['data'] as Map<String, dynamic>;
    return ResultadoPago(
      idTransaccion: idTransaccion,
      estado: (d['status'] as String?) ?? 'ERROR',
      referencia: (d['reference'] as String?) ?? '',
      centavos: (d['amount_in_cents'] as num?)?.toInt() ?? 0,
    );
  }

  /// Cruza la transacción con el viaje y guarda el resultado en Firestore.
  /// Devuelve un mensaje de error, o null si todo coincide.
  static Future<String?> registrarResultado(ResultadoPago r) async {
    final partes = r.referencia.split('-');
    if (partes.length != 3 || partes[0] != 'RPX') {
      return "Esta transacción no pertenece a un viaje de Rapxi.";
    }

    final viaje = await ViajesFirebase.leerViaje(partes[1]);
    if (viaje == null) return "No encontramos el viaje de este pago.";
    if (viaje.pagoReferencia != r.referencia) {
      return "La referencia del pago no coincide con la del viaje.";
    }
    if ((viaje.precio ?? -1) * 100 != r.centavos) {
      return "El monto pagado no coincide con el valor del viaje.";
    }

    var estado = 'pendiente';
    if (r.estado == 'APPROVED') estado = 'pagado';
    if (r.estado == 'DECLINED' || r.estado == 'ERROR' || r.estado == 'VOIDED') {
      estado = 'rechazado';
    }
    await ViajesFirebase.registrarPago(viaje.id, estado: estado, transaccion: r.idTransaccion);
    return null;
  }
}

/// Pantalla que se ve al volver del checkout de Wompi (solo en el navegador):
/// verifica el pago con Wompi y lo registra en el viaje.
class PantallaResultadoPago extends StatefulWidget {
  final String idTransaccion;
  final Widget siguiente;

  const PantallaResultadoPago({
    super.key,
    required this.idTransaccion,
    required this.siguiente,
  });

  @override
  State<PantallaResultadoPago> createState() => _PantallaResultadoPagoState();
}

class _PantallaResultadoPagoState extends State<PantallaResultadoPago> {
  ResultadoPago? _resultado;
  String? _error;
  bool _cargando = true;
  int _intentos = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _verificar();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _verificar({bool reiniciar = false}) async {
    _timer?.cancel();
    if (reiniciar) {
      setState(() {
        _cargando = true;
        _error = null;
      });
    }
    try {
      final r = await PagosWompi.consultar(widget.idTransaccion);
      final problema = await PagosWompi.registrarResultado(r);
      if (!mounted) return;
      setState(() {
        _resultado = r;
        _error = problema;
        _cargando = false;
      });
      // Si sigue en proceso, volvemos a consultar cada 4 segundos (máximo 10 veces).
      if (problema == null && r.estado == 'PENDING' && _intentos < 10) {
        _intentos++;
        _timer = Timer(const Duration(seconds: 4), _verificar);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _cargando = false;
        _error = "No se pudo verificar el pago. Revisa tu conexión e inténtalo de nuevo.";
      });
    }
  }

  void _continuar() {
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (context) => widget.siguiente),
    );
  }

  @override
  Widget build(BuildContext context) {
    final r = _resultado;

    IconData icono = Icons.hourglass_top_rounded;
    Color color = MyApp.azulPrincipal;
    String titulo = "Verificando tu pago...";
    String detalle = "Estamos confirmando el resultado con Wompi.";
    var puedeReintentar = false;

    if (!_cargando && _error != null && r == null) {
      icono = Icons.error_outline;
      color = Colors.redAccent;
      titulo = "No se pudo verificar";
      detalle = _error!;
      puedeReintentar = true;
    } else if (!_cargando && _error != null) {
      icono = Icons.warning_amber_rounded;
      color = Colors.orange;
      titulo = "No se pudo asociar el pago";
      detalle = _error!;
    } else if (r != null) {
      if (r.estado == 'APPROVED') {
        icono = Icons.check_circle;
        color = const Color(0xFF2E9E5B);
        titulo = "¡Pago aprobado!";
        detalle =
            "Se pagaron ${formatearPrecio(r.centavos ~/ 100)}. Tu viaje quedó pagado en Rapxi.";
      } else if (r.estado == 'PENDING') {
        titulo = "Pago en proceso";
        detalle = "Wompi todavía está procesando el pago. Esta pantalla se actualiza sola.";
        puedeReintentar = true;
      } else {
        icono = Icons.cancel_outlined;
        color = Colors.redAccent;
        titulo = "Pago no aprobado";
        detalle =
            "El pago fue rechazado o falló. Puedes intentarlo de nuevo desde el detalle del viaje.";
      }
    }

    return Scaffold(
      backgroundColor: MyApp.azulPrincipal,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 450),
                child: Container(
                  padding: const EdgeInsets.all(28.0),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black26,
                        blurRadius: 15,
                        offset: Offset(0, 5),
                      )
                    ],
                  ),
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(18),
                        decoration: const BoxDecoration(
                          color: Color(0x140C56C8),
                          shape: BoxShape.circle,
                        ),
                        child: _cargando
                            ? const SizedBox(
                                width: 56,
                                height: 56,
                                child: CircularProgressIndicator(strokeWidth: 4),
                              )
                            : Icon(icono, size: 56, color: color),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        _cargando ? "Verificando tu pago..." : titulo,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _cargando ? "Estamos confirmando el resultado con Wompi." : detalle,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 14, color: Colors.black54),
                      ),
                      if (r != null && !_cargando) ...[
                        const SizedBox(height: 12),
                        Text(
                          "ID de transacción: ${r.idTransaccion}",
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 11.5, color: Colors.black38),
                        ),
                      ],
                      const SizedBox(height: 24),
                      SizedBox(
                        width: double.infinity,
                        height: 50,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: MyApp.azulPrincipal,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          ),
                          onPressed: _continuar,
                          child: const Text(
                            "Continuar a Rapxi",
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                          ),
                        ),
                      ),
                      if (puedeReintentar && !_cargando) ...[
                        const SizedBox(height: 8),
                        TextButton(
                          onPressed: () => _verificar(reiniciar: true),
                          child: const Text("Verificar de nuevo"),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 9. CHAT PRIVADO
// ----------------------------------------------------
class ChatPrivadoScreen extends StatefulWidget {
  final Viaje viaje;
  final String rolUsuario;

  const ChatPrivadoScreen({
    super.key,
    required this.viaje,
    required this.rolUsuario,
  });

  @override
  State<ChatPrivadoScreen> createState() => _ChatPrivadoScreenState();
}

class _ChatPrivadoScreenState extends State<ChatPrivadoScreen> {
  final TextEditingController _msgController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  StreamSubscription<Viaje?>? _sub;

  late Viaje _v = widget.viaje;

  bool get _chatActivo => _v.estado == EstadoViaje.aceptado;

  String get _nombreContacto {
    if (widget.rolUsuario == "Pasajero") {
      return _v.conductorNombre ?? "Conductor";
    }
    return _v.pasajeroNombre;
  }

  @override
  void initState() {
    super.initState();
    _sub = ViajesFirebase.viajeStream(widget.viaje.id).listen((viaje) {
      if (mounted && viaje != null) {
        final hayMensajeNuevo = viaje.mensajes.length != _v.mensajes.length;
        setState(() => _v = viaje);
        if (hayMensajeNuevo) _irAlFinal();
      }
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _msgController.dispose();
    _scrollController.dispose();
    _sub?.cancel();
    super.dispose();
  }

  void _irAlFinal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _enviarMensaje() async {
    final texto = _msgController.text.trim();
    if (texto.isEmpty || !_chatActivo) return;
    _msgController.clear();
    try {
      await ViajesFirebase.agregarMensaje(_v, widget.rolUsuario, texto);
    } catch (e) {
      if (!mounted) return;
      mostrarSnack(context, "No se pudo enviar el mensaje: $e", esError: true);
      return;
    }
    // Muestra el mensaje enviado al instante, sin esperar la siguiente consulta.
    try {
      final viaje = await ViajesFirebase.leerViaje(_v.id);
      if (mounted && viaje != null) setState(() => _v = viaje);
    } catch (_) {}
    _irAlFinal();
  }

  @override
  Widget build(BuildContext context) {
    final mensajes = _v.mensajes;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_nombreContacto, style: const TextStyle(fontSize: 16)),
            Text(
              "Destino: ${_v.destino}",
              style: const TextStyle(fontSize: 12, color: Colors.white70),
            ),
          ],
        ),
        backgroundColor: MyApp.azulPrincipal,
        foregroundColor: Colors.white,
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: Column(
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                color: Colors.blue.shade50,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        "Pago: ${_v.metodoPago}  ·  Valor: ${_v.textoPrecio}",
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ),
                    const Icon(Icons.payment, size: 18, color: MyApp.azulPrincipal),
                  ],
                ),
              ),
              Expanded(
                child: ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.all(16),
                  itemCount: mensajes.length,
                  itemBuilder: (context, index) {
                    final msg = mensajes[index];
                    final bool esYo = msg["emisor"] == widget.rolUsuario;
                    final bool esSistema = msg["emisor"] == "sistema";

                    if (esSistema) {
                      return Center(
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 8),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: Colors.grey.shade200,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            msg["texto"]!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 12, color: Colors.black54),
                          ),
                        ),
                      );
                    }

                    return Align(
                      alignment: esYo ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        constraints: const BoxConstraints(maxWidth: 420),
                        decoration: BoxDecoration(
                          color: esYo ? MyApp.azulPrincipal : Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          msg["texto"]!,
                          style: TextStyle(color: esYo ? Colors.white : Colors.black87),
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (_chatActivo)
                SafeArea(
                  top: false,
                  child: Container(
                    padding: const EdgeInsets.all(8.0),
                    color: Colors.white,
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _msgController,
                            onSubmitted: (_) => _enviarMensaje(),
                            decoration: InputDecoration(
                              hintText: "Escribe un mensaje...",
                              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(24)),
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.send, color: MyApp.azulPrincipal),
                          onPressed: _enviarMensaje,
                        )
                      ],
                    ),
                  ),
                )
              else
                SafeArea(
                  top: false,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    color: Colors.grey.shade200,
                    child: const Text(
                      "Este viaje ya terminó. El chat está en modo lectura.",
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.black54, fontSize: 13),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// 10. HISTORIAL DE VIAJES
// ----------------------------------------------------
class HistorialScreen extends StatefulWidget {
  final UsuarioRegistrado usuario;
  const HistorialScreen({super.key, required this.usuario});

  @override
  State<HistorialScreen> createState() => _HistorialScreenState();
}

class _HistorialScreenState extends State<HistorialScreen> {
  @override
  Widget build(BuildContext context) {
    final esPasajero = widget.usuario.rol == "Pasajero";

    return Scaffold(
      appBar: AppBar(
        title: Text(esPasajero ? "Historial de Solicitudes" : "Historial de Viajes"),
        backgroundColor: MyApp.azulPrincipal,
        foregroundColor: Colors.white,
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: StreamBuilder<List<Viaje>>(
            stream: ViajesFirebase.historialDeStream(widget.usuario),
            builder: (context, snapshot) {
              if (!snapshot.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final viajes = snapshot.data!;
              if (viajes.isEmpty) {
                return Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    esPasajero
                        ? "Aún no has pedido ningún viaje."
                        : "Aún no has aceptado ningún viaje.",
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 16, color: Colors.grey),
                  ),
                );
              }
              return ListView(
                padding: const EdgeInsets.all(16),
                children: viajes.map((viaje) {
                  return _HistorialItem(
                    viaje: viaje,
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => DetalleViajeScreen(
                            viaje: viaje,
                            usuario: widget.usuario,
                          ),
                        ),
                      );
                    },
                  );
                }).toList(),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _HistorialItem extends StatelessWidget {
  final Viaje viaje;
  final VoidCallback onTap;

  const _HistorialItem({required this.viaje, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final califica = viaje.calificacion != null ? "  ·  ★ ${viaje.calificacion}" : "";

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        onTap: onTap,
        leading: Icon(viaje.iconoEstado, color: viaje.colorEstado),
        title: Text(viaje.destino, style: const TextStyle(fontWeight: FontWeight.bold)),
        subtitle: Text("${formatearFecha(viaje.fecha)}$califica"),
        trailing: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(viaje.textoPrecio, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
            Text(viaje.textoEstado, style: TextStyle(fontSize: 11, color: viaje.colorEstado)),
          ],
        ),
      ),
    );
  }
}