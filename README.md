# ComradeNet

ComradeNet is a Wi-Fi security testing tool for lab and training use. It
runs two attacks: **Handshake Snooper** and **Captive Portal**.

ComradeNet is a modified version of Fluxion 6.39. It is released under the
GNU General Public License v3 (see [LICENSE](LICENSE)).

## Requirements

- Linux (Kali Linux recommended).
- An external Wi-Fi adapter with monitor mode and packet injection.
- Root access.

## Run

```
git clone https://github.com/J-ohnP-aul/ComradeNet.git
cd ComradeNet
sudo ./comradenet.sh
```

There is no built-in updater. The code in this repository is the version
that runs.

## The Captive Portal flow

1. Pick a wireless adapter.
2. Type the network name (SSID). The default is `Free WiFi`.
3. Pick **Captive Portal** in the attack menu.
4. Pick the first portal page, **Generic English**.
5. ComradeNet starts a fake access point, DHCP, DNS and the web server.
6. A client that joins the network sees the voucher page: **Enter your
   voucher code**.
7. The client types any code. The code is saved to the log, and the page
   shows **Voucher accepted**, then closes its window.
8. The portal stays on until you stop ComradeNet.

Handshake Snooper is unchanged.

## Tests

```
bash tests/run_safe_suite.sh
```

## Credits

ComradeNet is based on Fluxion by FluxionNetwork and its contributors
(Cyberfee, l3op, dlinkproto, vk496, MPX4132). Fluxion is a remake of linset
by vk496.

## Disclaimer

Use ComradeNet only on networks that you own or that you have written
permission to test. The authors are not responsible for misuse or damage.
