"""Permission sheets, app-owned usage descriptions and process-local language."""
import secrets
import time
import unittest

from lifecycle import EngineCase, ROOT, center, node, until
from counter import pixel


NO = ("Não Permitir", "deny")
YES = ("Permitir", "allow")
FULL = ("Permitir Acesso Total", "allow")


class PromptLocale(EngineCase):
    def start(self, language="pt-BR"):
        path = str(ROOT / "build/fixtures/prompt/Prompt.app")
        inspection = self.client.manage("inspect", args={"path": path})
        args = dict(path=path, build=inspection["build"], name=secrets.token_hex(4))
        if language is not None:
            args["language"] = language
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        if language is not None:
            locale = language.replace("-", "_")
            actual = node(run.call("tree"), "locale")["label"].split()
            self.assertEqual(actual[:3], [language, locale, language])
            self.assertEqual(actual[3].split("@")[0], locale)
        return run

    def sheet(self, run, key, service, title, text, buttons, *, staged=False, request=None):
        if request:
            self.assertTrue(run.tap(request)["dispatched"])
        deadline = time.monotonic() + 5
        while True:
            tree = run.call("tree")
            labels = [n.get("label") for n in tree["nodes"]]
            controls = [n for n in tree["nodes"] if n["role"] == "button"
                        and (not n.get("id") or n["id"].startswith("kTCCService"))]
            if title in labels and len(controls) == len(buttons) and all(n["frame"][3] for n in controls):
                break
            if time.monotonic() >= deadline:
                self.fail(f"Missing {key} prompt {title!r}, observed {labels}")
            time.sleep(.04)

        self.assertEqual(run.call("permissions")["waiting"], [key])
        self.assertIn(text, labels)
        if service:
            suffix = "-staged-alert" if staged else "-alert"
            self.assertEqual(node(tree, "kTCCService" + service + suffix)["label"], title)
        for item, (label, suffix) in zip(controls, buttons):
            self.assertEqual(item["label"], label)
            expected = f"kTCCService{service}-{suffix}-button" if service else None
            self.assertEqual(item.get("id"), expected)
            self.assertFalse(item.get("covered"))
            x, y, width, height = item["frame"]
            self.assertGreaterEqual(min(x, y), 0)
            self.assertGreaterEqual(height, 44)
            self.assertLessEqual(x + width, tree["geometry"]["width"])
            self.assertLessEqual(y + height, tree["geometry"]["height"])
        return tree, controls

    def select(self, run, prompt, index, state=None, callback=None):
        tree, controls = prompt
        x, y = center(controls[index])
        args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        self.assertTrue(run.call("touch", args, self.client.reserve())["dispatched"])
        if state:
            key, expected = state
            until(lambda: not run.call("permissions")["waiting"])
            self.assertEqual(run.call("permissions")["states"][key], expected)
        if callback:
            until(lambda: node(run.call("tree"), "result")["label"] == callback)

    def check_tones(self, run, prompt, dark):
        tree, controls = prompt
        card = node(tree, "kTCCServiceCamera-alert")["frame"]
        x, y, _, height = controls[0]["frame"]
        mid = y + height // 2
        # Sample the card gutter and the button fill, clear of glyphs and corners.
        end = time.monotonic() + 4
        while True:
            png = run.call("shot", {"scale": 1})["data"]
            card_rgb = pixel(png, card[0] + 8, mid)
            button_rgb = pixel(png, x + 10, mid)
            if (dark and max(card_rgb) + 12 < min(button_rgb) < 125) or (
                    not dark and min(card_rgb) - 12 > max(button_rgb) > 150):
                return
            if time.monotonic() >= end:
                self.fail(f"Unexpected sheet colors {card_rgb}, {button_rgb}, dark={dark}")
            time.sleep(.05)

    def test_default_language_and_light_camera(self):
        run = self.start(None)
        prompt = self.sheet(run, "camera", "Camera", "Allow “Prompt Lab” to access your camera?",
                            "Camera access is 100% optional.", [("Don’t Allow", "deny"), ("Allow", "allow")],
                            request="camera")
        self.check_tones(run, prompt, dark=False)
        self.select(run, prompt, 0, ("camera", "denied"), "camera denied")

    def test_two_languages_keep_prompts_and_decisions_local(self):
        english = self.start("en-US")
        portuguese = self.start("pt-BR")
        first = self.sheet(english, "camera", "Camera", "Allow “Prompt Lab” to access your camera?",
                           "Camera access is 100% optional.", [("Don’t Allow", "deny"), ("Allow", "allow")],
                           request="camera")
        second = self.sheet(portuguese, "camera", "Camera", "Permitir que “Prompt Lab” acesse sua câmera?",
                            "Camera access is 100% optional.", [NO, YES], request="camera")
        self.select(english, first, 1, ("camera", "granted"), "camera granted")
        other = portuguese.call("permissions")
        self.assertEqual(other["waiting"], ["camera"])
        self.assertEqual(other["states"]["camera"], "undetermined")
        self.select(portuguese, second, 0, ("camera", "denied"), "camera denied")
        self.assertEqual(english.call("permissions")["states"]["camera"], "granted")

    def test_brazilian_portuguese_dark_camera_and_microphone(self):
        run = self.start()
        run.call("appearance", {"value": "dark"}, self.client.reserve())
        until(lambda: run.call("look")["style"] == "dark")
        prompt = self.sheet(run, "camera", "Camera", "Permitir que “Prompt Lab” acesse sua câmera?",
                            "Camera access is 100% optional.", [NO, YES], request="camera")
        self.check_tones(run, prompt, dark=True)
        self.select(run, prompt, 1, ("camera", "granted"), "camera granted")
        prompt = self.sheet(run, "microphone", "Microphone", "Permitir que “Prompt Lab” acesse seu microfone?",
                            "Test microphone authorization.", [NO, YES], request="microphone")
        self.select(run, prompt, 0, ("microphone", "denied"), "microphone denied")

    def test_contacts_and_photos_keep_stages_and_limited_access(self):
        run = self.start()
        first = self.sheet(run, "contacts", "AddressBook", "Permitir que “Prompt Lab” acesse seus contatos?",
                           "Test sharing contacts.", [NO, ("Continuar", "learn-more")],
                           staged=True, request="contacts")
        self.select(run, first, 1)
        second = self.sheet(run, "contacts", "AddressBook", "Como deseja compartilhar seus contatos?",
                            "Você pode selecionar os contatos que deseja compartilhar agora e adicionar "
                            "outros depois. O acesso total permite que o app veja todos os seus contatos.",
                            [("Selecionar Contatos", "limited"), ("Compartilhar Todos os Contatos", "allow")])
        self.assertEqual(run.call("permissions")["states"]["contacts"], "undetermined")
        self.select(run, second, 0, ("contacts", "limited"), "contacts granted")
        photos = self.sheet(run, "photos", "Photos", "Permitir que “Prompt Lab” acesse sua fototeca?",
                            "Test photo authorization.", [("Selecionar Fotos", "limited"), FULL, NO],
                            staged=True, request="photos")
        self.select(run, photos, 0, ("photos", "limited"), "photos limited")
        # Existing photo access also permits adding a photo without a new sheet.
        self.assertTrue(run.tap("photos-add")["dispatched"])
        until(lambda: node(run.call("tree"), "result")["label"] == "photos granted")
        self.assertEqual(run.call("permissions")["waiting"], [])
        run.call("permission", {"name": "photos", "value": "undetermined"}, self.client.reserve())
        add = self.sheet(run, "photos-add", "PhotosAdd",
                         "Permitir que “Prompt Lab” adicione fotos e vídeos à sua fototeca?",
                         "Test adding a photo.", [NO, YES], request="photos-add")
        self.select(run, add, 1, ("photos-add", "granted"), "photos granted")

    def test_calendar_write_only_and_full_access_have_different_results(self):
        run = self.start()
        write = self.sheet(run, "calendar", "Calendar",
                           "Permitir que “Prompt Lab” adicione eventos ao seu calendário?",
                           "Test adding an event.", [NO, YES], request="calendar-add")
        self.select(run, write, 1, ("calendar", "limited"), "calendar-add granted")
        run.call("permission", {"name": "calendar", "value": "undetermined"}, self.client.reserve())
        full = self.sheet(run, "calendar", "Calendar", "Permitir que “Prompt Lab” acesse seu calendário?",
                          "Test full calendar access.", [FULL, NO], staged=True, request="calendar")
        self.select(run, full, 0, ("calendar", "granted"), "calendar granted")
        reminders = self.sheet(run, "reminders", "Reminders", "Permitir que “Prompt Lab” acesse seus lembretes?",
                               "Test reminder authorization.", [NO, YES], request="reminders")
        self.select(run, reminders, 0, ("reminders", "denied"), "reminders denied")

    def test_location_upgrade_and_notification_copy(self):
        run = self.start()
        location = self.sheet(run, "location", None, "Permitir que “Prompt Lab” use sua localização?",
                              "Test foreground location.",
                              [("Permitir Uma Vez", ""), ("Permitir Durante o Uso do App", ""), ("Não Permitir", "")],
                              request="location")
        self.select(run, location, 1, ("location", "granted"))
        upgrade = self.sheet(run, "location", None,
                             "Permitir que “Prompt Lab” use sua localização mesmo quando você não estiver usando o app?",
                             "Test background location.",
                             [("Manter Apenas Durante o Uso", ""), ("Alterar para Permitir Sempre", "")],
                             request="location-always")
        self.select(run, upgrade, 1, ("location", "always"))
        notifications = self.sheet(run, "notifications", None, "“Prompt Lab” gostaria de enviar notificações",
                                   "As notificações podem incluir alertas, sons e avisos nos ícones. "
                                   "Você pode configurar essas opções nos Ajustes.", [NO, YES],
                                   request="notifications")
        self.select(run, notifications, 1, ("notifications", "granted"), "notifications granted")

    def test_tracking_speech_and_motion_keep_their_decisions(self):
        run = self.start()
        tracking = self.sheet(run, "tracking", "UserTracking",
                              "Permitir que “Prompt Lab” rastreie sua atividade em apps e sites de outras empresas?",
                              "Test tracking authorization.", [("Pedir ao App para Não Rastrear", "deny"), YES],
                              request="tracking")
        self.select(run, tracking, 0, ("tracking", "denied"), "tracking denied")
        speech = self.sheet(run, "speech", "SpeechRecognition",
                            "Permitir que “Prompt Lab” use o reconhecimento de fala para acessar o que você diz?",
                            "Test speech authorization.", [NO, YES], request="speech")
        self.select(run, speech, 1, ("speech", "granted"), "speech granted")
        motion = self.sheet(run, "motion", "Motion",
                            "Permitir que “Prompt Lab” acesse seus dados de movimento e atividade física?",
                            "Test activity authorization.", [NO, YES], request="motion")
        self.select(run, motion, 0, ("motion", "denied"), "motion denied")


if __name__ == "__main__":
    unittest.main(verbosity=2)
