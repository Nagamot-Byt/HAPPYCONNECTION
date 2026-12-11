========================================================================
             MEDLINK CONNECT — PAQUETE DE INSTALACIÓN LINUX
========================================================================

INSTALACIÓN EN 1 CLIC:

1. Haz doble clic en "MedLinkConnect_Linux_<arch>.run".
   (También puedes ejecutar ./MedLinkConnect_Linux_<arch>.run en una terminal.)
   No lo ejecutes con sudo ni como root.
2. Si el sistema no abre el archivo (por ejemplo, tras descargarlo del navegador),
   dale permiso de ejecución y vuelve a intentarlo:
     chmod +x MedLinkConnect_Linux_<arch>.run
     ./MedLinkConnect_Linux_<arch>.run
3. El instalador copia la aplicación a ~/.local/share/medlink_connect
   y crea accesos directos en el Menú de Aplicaciones y el Escritorio.
4. Inicia "MedLink Connect" desde tu Menú o Escritorio.

ALTERNATIVA PORTABLE:

- Extrae MedLinkConnect_Linux_<arch>.tar.gz y ejecuta
  ./instalar_medlink_connect.sh.

ALTERNATIVA DEBIAN/UBUNTU:

- sudo apt install ./medlink-connect_<version>_<arch>.deb

NOTAS:

- El cliente RDP embebido (FreeRDP 3) viaja DENTRO del paquete
  (bundle/lib/libfreerdp3.so.3, libfreerdp-client3.so.3 y libwinpr3.so.3),
  tanto en el .deb como en el .run/.tar.gz. No necesitas instalar Remmina,
  xfreerdp ni libfreerdp del sistema para usarlo.
  Verifica el empaquetado con: ldd bundle/medlink_connect
- REQUISITOS DEL SISTEMA: glibc 2.34 o superior y estas bibliotecas de
  ejecución: libgnutls30, libfuse3-3, libavahi-client3, libasound2, libopus0,
  libkrb5-3, libxkbfile1, libpixman-1-0 y libssl3. El .deb las declara como
  dependencias; en el .run/.tar.gz instálalas si el binario no arranca con
  "error while loading shared libraries".
  Distribuciones probadas: Ubuntu 22.04+ / Debian 12+. En Ubuntu 20.04 o
  Debian 11 (glibc 2.31) el binario no arranca.
- El cliente externo (Remmina o xfreerdp3) NO se instala automáticamente al
  abrir la aplicación: solo se verifica y ofrece instalarlo si eliges usar el
  cliente externo o si el motor embebido no está disponible.
  Si prefieres instalarlo manualmente: sudo apt install remmina remmina-plugin-rdp.
- Las rutas del túnel dividido requieren sudo/polkit; la app lo solicita
  cuando hace falta.
- El Wi-Fi usa NetworkManager (nmcli). Requiere NetworkManager activo y un
  usuario autorizado para gestionar conexiones. Si nmcli no está instalado,
  conecta la red desde los ajustes del sistema y pulsa "Detectar red actual".
- Si aparece "No se encontró el archivo o directorio" al abrir el acceso
  directo, reinstala con el .run actualizado sin sudo. El instalador verifica
  que exista ~/.local/share/medlink_connect/medlink_connect y genera el
  acceso con la ruta absoluta correcta.

========================================================================
