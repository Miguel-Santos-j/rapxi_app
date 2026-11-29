
<p align="center">
  <img src="rapxi_logo.png" width="200" alt="Logo de Rapxi" />
</p>

<h1 align="center">Rapxi 🛵</h1>

<p align="center">
  <b>Tu camino, nuestra ruta.</b><br>
  App de mototaxi hecha en Quibdó, Chocó, para conectar pasajeros y conductores.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Flutter-02569B?style=for-the-badge&logo=flutter&logoColor=white" />
  <img src="https://img.shields.io/badge/Dart-0175C2?style=for-the-badge&logo=dart&logoColor=white" />
  <img src="https://img.shields.io/badge/Firebase-FFCA28?style=for-the-badge&logo=firebase&logoColor=black" />
</p>

---

## ✨ Funciones

### Pasajero
- Inicio de sesión y registro con validaciones claras
- Mapa de Quibdó con tu ubicación (GPS) y búsqueda de barrios y lugares
- Ruta por las calles con distancia, tiempo y precio sugerido
- Propón tu precio y negocia con el conductor (contraoferta)
- Seguimiento de la moto en el mapa y chat con el conductor
- Botón de emergencia, compartir viaje y calificación al terminar
- Historial de solicitudes

### Conductor
- Registro en 4 pasos (datos personales, moto, documentos y acceso)
- Cuenta en revisión hasta que un administrador la aprueba
- Solicitudes de viaje en tiempo real: aceptar o contraofertar
- Panel con lo ganado hoy, viajes completados y calificación
- Historial de viajes

### Administrador
- Panel para revisar conductores: aprobar, rechazar o suspender
- Contacto por WhatsApp o llamada, mensaje para el conductor y notas internas

---

## 🧰 Tecnologías

- **Flutter / Dart**: interfaz de la app (probada en Chrome)
- **Firebase Auth y Cloud Firestore**: usuarios y viajes
- **OpenStreetMap + flutter_map**: mapas
- **OSRM**: rutas por las calles
- **Nominatim**: búsqueda de lugares
- **Wompi (modo pruebas)**: pago en línea, sin dinero real

---

## 🚀 Cómo correr el proyecto

1. Instala [Flutter](https://docs.flutter.dev/get-started/install).
2. Clona el repositorio:

```bash
git clone https://github.com/Miguel-Santos-j/rapxi_app.git
cd rapxi_app
```

3. Instala las dependencias y ejecuta en Chrome:

```bash
flutter pub get
flutter run -d chrome
```

---

## 👥 Equipo

Proyecto desarrollado en el SENA, Quibdó, Chocó 💙

- Miguel Santos
- (agrega aquí a tus compañeros)
