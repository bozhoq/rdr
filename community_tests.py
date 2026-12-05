import base64
from contextlib import closing
import io
import json
import os
import sqlite3
import tempfile
import unittest
from datetime import datetime, timezone
from unittest.mock import patch
from urllib.error import URLError
from uuid import UUID

import rider_community as service
import rider_sos
import rider_discovery
import rider_demo
import rider_identity
import hashlib


class CommunityTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, {"RIDER_DB": directory + "/rider.sqlite3"}))
        self.now = datetime.fromisoformat("2026-12-31T22:00:00+03:00").timestamp()
        self.clock = self.enterContext(patch.object(service.time, "time", side_effect=lambda: self.now))
        self.me = "a" * 72
        self.audience = "b" * 72
        self.totals = {"sessions": 1, "seconds": 900, "jumps": 2, "height": 5.2, "airtime": 3.1}
        self.ride = dict(id=str(UUID(int=1)), startedAt=self.now - 1000, seconds=900, jumps=2, scoringJumps=2, height=5.2, airtime=3.1)

    def call(self, method, path, token, data=None, expect=200, raw=False):
        payload = json.dumps(data).replace("/", r"\/").encode() if data is not None else b""
        env = dict(REQUEST_METHOD=method, PATH_INFO=path, CONTENT_LENGTH=str(len(payload)))
        env["wsgi.url_scheme"] = "https"
        env["wsgi.input"] = io.BytesIO(payload)
        env["HTTP_AUTHORIZATION"] = "Bearer " + token
        headers = []
        response = b"".join(service.application(env, lambda status, _: headers.append(status)))
        self.assertEqual(int(headers[0].split()[0]), expect, response)
        return response if raw else json.loads(response)

    def publish(self, token, handle):
        return self.call("PUT", "/me", token, dict(name=handle, username=handle, totals=self.totals, records=[]))

    def stats(self, rides, revision=0, expect=200):
        return self.call("PUT", "/statistics", self.me, dict(generatedAt=self.now + revision,
                         update=dict(year=2026, rides=rides, totals=self.totals, records=[])), expect=expect)

    def ranking(self, year):
        return self.call("POST", "/tops", self.me, {"metric": "rank", "season": year})

    def test_telegram_callback_and_repeat_login(self):
        self.enterContext(patch.dict(os.environ, {
            "RIDER_TELEGRAM_CLIENT_ID": "1234", "RIDER_TELEGRAM_CLIENT_SECRET": "test-only",
            "RIDER_TELEGRAM_CALLBACK": "https://example.invalid/auth/telegram/callback"}))
        self.assertEqual(self.call("GET", "/account", self.me)["methods"], {"email":False,"telegram":True})

        def begin(device, intent="login"):
            return self.call("POST", "/account/identity/start", device, {"provider":"telegram","intent":intent})["state"]

        def callback(state, query):
            env = dict(REQUEST_METHOD="GET", PATH_INFO="/auth/telegram/callback",
                       QUERY_STRING=f"state={state}&{query}", **{"wsgi.url_scheme":"https"})
            headers = []
            body = b"".join(service.application(env, lambda status, _: headers.append(status)))
            return headers[0], body.decode()

        def finish(device, state, status=200, **extra):
            return self.call("POST", "/account/identity/finish", device,
                             {"provider":"telegram","state":state,**extra}, expect=status)

        with patch.object(service.rider_identity, "subject", return_value=("stable-subject","Андрей")) as subject:
            state = begin(self.me)
            self.assertEqual(finish(self.me, state, code="not-authoritative")["step"], "pending")
            finish(self.audience, state, 403)
            status, page = callback(state, "code=provider-only-code")
            self.assertEqual(status, "200 OK")
            self.assertIn("Вернуться в Rider", page)
            self.assertNotIn("provider-only-code", page)
            self.assertEqual(finish(self.me, state)["step"], "complete")
            self.assertEqual(subject.call_args.args[1], {"code":"provider-only-code"})
            finish(self.me, state, 403)
            self.assertEqual(callback(state, "code=again")[0], "400 Bad Request")
            first = self.call("GET", "/registration", self.me)
            self.assertFalse(first["required"])
            self.assertEqual(first["name"], "Андрей")
            state = begin(self.audience)
            callback(state, "code=fresh-code")
            subject.return_value = ("stable-subject","Другое имя")
            self.assertEqual(finish(self.audience, state)["step"], "complete")
            self.assertEqual(first["profileID"], self.call("GET", "/registration", self.audience)["profileID"])
            self.assertEqual(self.call("GET", "/registration", self.audience)["name"], "Андрей")
            other_device = "d"*72
            self.publish(other_device, "other_rider")
            state = begin(other_device, "link")
            callback(state, "code=already-linked")
            finish(other_device, state, 409)
            subject.return_value = ("another-subject","Новое имя")
            state = begin(other_device, "link")
            callback(state, "code=new-link")
            self.assertEqual(finish(other_device, state)["step"], "complete")
            self.assertEqual(self.call("GET", "/registration", other_device)["name"], "other_rider")

        state = begin("c"*72)
        callback(state, "error=access_denied")
        self.assertEqual(finish("c"*72, state)["step"], "cancelled")

    def test_season_totals_privacy_and_retries(self):
        self.call("GET", "/statistics", self.me, expect=403)
        self.stats([self.ride], expect=403)
        rider = self.publish(self.me, "rider")["mine"]
        self.publish(self.audience, "viewer")
        self.assertEqual(self.stats([self.ride]), {"year": 2026, "followers": 0})
        self.assertEqual(self.ranking(2026)[0]["points"], 145)
        self.call("PUT", "/follow/" + rider["id"], self.audience)
        self.call("PUT", "/follow/" + rider["id"], self.audience)
        self.assertEqual(self.call("GET", "/statistics", self.me)["followers"], 1)
        self.assertEqual(self.ranking(2026)[0]["points"], 165)
        self.stats([self.ride, self.ride], expect=400)
        self.stats([], revision=2)
        self.stats([self.ride], revision=1)
        self.assertEqual(self.ranking(2026)[0]["points"], 20)
        self.now = datetime.fromisoformat("2027-01-01T00:00:00+03:00").timestamp()
        self.assertEqual([row["points"] for row in self.ranking(2027)], [0, 0])
        self.assertEqual(self.ranking(2026), [])
        self.stats([self.ride], expect=409)
        self.call("DELETE", "/me", self.me)
        self.call("GET", "/statistics", self.me, expect=410)

    def test_scoring_threshold_legacy_and_points_above_s(self):
        self.publish(self.me, "rider")
        self.stats([dict(self.ride, height=1.999, scoringJumps=1)], expect=400)
        self.stats([dict(self.ride, height=2, scoringJumps=3)], expect=400)
        small = dict(self.ride, height=1.999, scoringJumps=0)
        self.stats([small])
        self.assertEqual(self.ranking(2026)[0]["points"], 75)
        self.stats([dict(small, height=2, scoringJumps=1)], revision=1)
        self.assertEqual(self.ranking(2026)[0]["points"], 80)
        legacy = {key: value for key, value in self.ride.items() if key != "scoringJumps"}
        self.stats([legacy], revision=2)
        self.assertEqual(self.ranking(2026)[0]["points"], 135)
        long_season = [dict(id=str(UUID(int=i + 10)), startedAt=self.now - i * 86400,
                            seconds=28800, jumps=0, scoringJumps=0) for i in range(1, 8)]
        self.stats(long_season, revision=3)
        self.assertEqual(self.ranking(2026)[0]["points"], 3660)

    def test_missions_use_session_metrics(self):
        self.publish(self.me, "rider")
        self.stats([dict(self.ride, mission="jumps1", scoringJumps=1)])
        self.assertEqual(self.ranking(2026)[0]["points"], 146)
        self.stats([dict(self.ride, mission="route1")], revision=1)
        self.assertEqual(self.ranking(2026)[0]["points"], 145)
        self.stats([dict(self.ride, mission="route1", missionDistance=1000)], revision=2)
        self.assertEqual(self.ranking(2026)[0]["points"], 151)
        self.stats([dict(self.ride, mission="height3", seconds=899)], revision=3)
        self.assertEqual(self.ranking(2026)[0]["points"], 144)
        self.stats([dict(self.ride, mission="unknown")], expect=400)

    def test_nearby_sos_selection_and_delivery(self):
        uid = str(UUID(int=321))
        coords = dict(latitude=45, longitude=33, accuracy=10, capturedAt=self.now)
        payload = dict(id=uid, name="Rider", equipment="Core · Jaime", location=coords)
        self.call("POST", "/sos", self.me, payload, expect=503)

        self.call("PUT", "/sos/receiver", self.audience, dict(token="a1" * 32,
                  location=dict(coords, latitude=45.012)))
        far = "c" * 72
        self.call("PUT", "/sos/receiver", far, dict(token="a2" * 32, location=dict(coords, latitude=45.014)))
        stale = "d" * 72
        self.call("PUT", "/sos/receiver", stale, dict(token="a3" * 32,
                  location=dict(coords, capturedAt=self.now - 46)), expect=400)

        db = sqlite3.connect(os.environ["RIDER_DB"])
        self.addCleanup(db.close)
        db.execute("PRAGMA foreign_keys=ON")
        rider_sos.worker_batch(db, None)
        response = self.call("POST", "/sos", self.me, payload)
        self.assertEqual(response["recipients"], 1)
        self.assertEqual(response["pending"], 1)
        self.assertEqual(self.call("POST", "/sos", self.me, payload), response)
        self.assertEqual(self.call("GET", "/sos/inbox", far), [])
        self.assertEqual(self.call("GET", "/sos/inbox", self.audience)[0]["equipment"], "Core · Jaime")
        path = "/sos/" + uid + "/receipt"
        self.call("GET", path, self.audience, expect=404)

        delivered = []
        def push(token, identifier, expiration, name, equipment, reply):
            delivered.append((token, identifier, name, equipment, reply))
            return "accepted"
        rider_sos.worker_batch(db, push)
        self.assertEqual(delivered, [("a1" * 32, uid, "Rider", "Core · Jaime", False)])
        self.assertEqual(self.call("GET", path, self.me)["acceptedByAPNs"], 1)
        self.now += rider_sos.VISIBLE_SECONDS + 1
        rider_sos.worker_batch(db, None)
        self.assertEqual(self.call("GET", "/sos/inbox", self.audience), [])

    def test_lan_sos_between_nearby_phones_without_apns(self):
        self.enterContext(patch.dict(os.environ, {"RIDER_SOS_FOREGROUND": "1"}))
        coords = dict(latitude=45.0, longitude=35.0, accuracy=12, capturedAt=self.now)
        far = "c" * 72
        opted_out = "d" * 72
        for device, name in [(self.me, "sender"), (self.audience, "receiver"),
                             (far, "far_rider"), (opted_out, "opted_out")]:
            self.publish(device, name)
            location = dict(coords, latitude=46.0) if device == far else coords
            self.call("PUT", "/sos/foreground", device, {"location":location})
        self.call("PUT", "/people/preferences", opted_out,
                  {kind:kind != "sos" for kind in rider_discovery.ALERT_KINDS})
        self.assertEqual(self.call("GET", "/sos/status", self.me), {"ready":True,"foreground":True})

        for sender, receiver, key in [(self.me, self.audience, 700), (self.audience, self.me, 701)]:
            uid = str(UUID(int=key))
            path = "/sos/" + uid
            result = self.call("POST", "/sos", sender, dict(id=uid, name="Rider", location=coords))
            self.assertEqual((result["recipients"], result["inApp"], result["seenInApp"]), (1,1,0))
            for excluded in (sender, far, opted_out):
                self.assertEqual(self.call("GET", "/sos/inbox", excluded), [])
            self.assertEqual([row["id"] for row in self.call("GET", "/sos/inbox", receiver)], [uid])
            self.call("GET", "/sos/inbox", receiver)
            receipt = self.call("GET", path + "/receipt", sender)
            self.assertEqual((receipt["seenInApp"], receipt["openedInApp"]), (1,0))
            self.call("PUT", path + "/opened", far, expect=404)
            self.call("PUT", path + "/opened", receiver)
            self.call("PUT", path + "/opened", receiver)
            self.assertEqual(self.call("GET", path + "/receipt", sender)["openedInApp"], 1)
            self.call("PUT", path + "/decision", receiver, {"action":"accept"})
            self.assertEqual(len(self.call("GET", path + "/receipt", sender)["responders"]), 1)
            self.call("PUT", path + "/close", sender)
            self.assertEqual(self.call("GET", "/sos/inbox", receiver), [])
            self.call("PUT", path + "/opened", receiver, expect=404)

        self.call("DELETE", "/sos/receiver", self.audience)
        uid = str(UUID(int=702))
        result = self.call("POST", "/sos", self.me, dict(id=uid, name="Rider", location=coords))
        self.assertEqual(result["recipients"], 0)
        self.call("PUT", "/sos/foreground", self.audience, {"location":coords})
        self.assertEqual(self.call("GET", "/sos/inbox", self.audience)[0]["id"], uid)

    def test_sos_ignores_stale_receiver_location(self):
        with patch.dict(os.environ, {"RIDER_SOS_FOREGROUND": "1"}):
            fix = {"latitude": 45, "longitude": 33, "accuracy": 10, "capturedAt": self.now}
            self.call("PUT", "/sos/foreground", self.audience, {"location":fix})
            self.now += 91
            signal = {"id":str(UUID(int=2001)), "name":"Андрей", "location":dict(fix, capturedAt=self.now)}
            self.assertEqual(self.call("POST", "/sos", self.me, signal)["recipients"], 0)

    def test_sos_accept_skip_and_sender_notification(self):
        coords = dict(latitude=45, longitude=33, accuracy=10, capturedAt=self.now)
        uid = str(UUID(int=322))
        person_a = self.audience
        person_b = "c" * 72
        sender_token = "b1" * 32
        self.call("PUT", "/sos/device", self.me, {"token": sender_token})
        for account, token in [(person_a, "b2" * 32), (person_b, "b3" * 32)]:
            self.call("PUT", "/sos/receiver", account, dict(token=token, location=coords))
        db = sqlite3.connect(os.environ["RIDER_DB"])
        self.addCleanup(db.close)
        db.execute("PRAGMA foreign_keys=ON")
        rider_sos.worker_batch(db, None)
        self.call("POST", "/sos", self.me, dict(id=uid, name="Sender", location=coords))

        endpoint = "/sos/" + uid
        self.call("PUT", endpoint + "/decision", "e" * 72, {"action": "accept"}, expect=404)
        decision = {"action": "accept", "name": "Nearby Rider"}
        for _ in range(2):
            result = self.call("PUT", endpoint + "/decision", person_a, decision)
            self.assertEqual(result["action"], "accept")
        self.call("PUT", endpoint + "/decision", person_b, {"action": "skip"})
        self.assertEqual(self.call("GET", "/sos/inbox", person_b), [])
        self.assertEqual(self.call("GET", "/sos/inbox", person_a)[0]["decision"], "accept")
        receipt = self.call("GET", endpoint + "/receipt", self.me)
        self.assertEqual([r["name"] for r in receipt["responders"]], ["Nearby Rider"])
        self.assertEqual(receipt["pending"], 0)
        self.assertEqual(receipt["location"]["latitude"], coords["latitude"])
        self.call("GET", endpoint + "/receipt", person_a, expect=404)

        delivered = []
        def push(token, identifier, expiration, name, equipment, reply):
            delivered.append((token, identifier, name, reply))
            return "accepted"
        rider_sos.worker_batch(db, push)
        rider_sos.worker_batch(db, push)
        self.assertEqual(delivered, [(sender_token, uid, "Nearby Rider", True)])

    def test_name_handle_and_nearby_search_respect_visibility(self):
        profile = dict(name="Алёна Ветер", username="wind_test", totals=self.totals, records=[])
        self.call("PUT", "/me", self.me, profile)
        self.publish(self.audience, "viewer")
        def search(**criteria):
            return self.call("POST", "/people/search", self.audience, criteria)
        for query in ("алена", "@wind_", "ВЕТЕР"):
            found = search(query=query)["people"]
            self.assertEqual([(p["username"], p["name"]) for p in found], [("wind_test", "Алёна Ветер")])
        post = str(UUID(int=810))
        self.call("PUT", "/posts/" + post, self.me, dict(id=post, caption="Демо", photo="/9j/2Q==",
                  location=dict(name="Тест", latitude=1.1, longitude=2.2)))
        self.assertTrue(search(lat=1, lon=2)["nearby"])
        self.assertFalse(search(lat=50, lon=40)["nearby"])
        self.call("PUT", "/me", self.me, dict(profile, publicProfile=False))
        self.assertFalse(search(lat=1, lon=2)["nearby"])
        self.assertFalse(search(query="ветер")["people"])

    def test_mentions_prioritize_connections_without_duplicates_or_private_profiles(self):
        current = self.publish(self.me, "katya_me")["mine"]["id"]
        followed = self.publish(self.audience, "katya_sunset")["mine"]["id"]
        follower = self.publish("c" * 72, "katya_shmatya")["mine"]["id"]
        self.publish("d" * 72, "katya_kitersha")
        self.publish("e" * 72, "katya_private")
        self.call("PATCH", "/me", "e" * 72, {"publicProfile": False})
        self.call("PUT", "/follow/" + followed, self.me)
        self.call("PUT", "/follow/" + current, self.audience)
        self.call("PUT", "/follow/" + current, "c" * 72)
        result = self.call("POST", "/people/search", self.me, {"query": " @KATYA_ ", "mentions": True})
        self.assertEqual([p["id"] for p in result["following"]], [followed])
        self.assertEqual([p["id"] for p in result["followers"]], [follower])
        self.assertEqual([p["username"] for p in result["people"]], ["katya_kitersha"])
        self.assertEqual(self.call("POST", "/people/search", self.me,
                                   {"query": "@", "mentions": True})["people"], [])

    def test_phone_and_sms_routes_are_unavailable(self):
        self.publish(self.me, "person")
        for method, path in (("GET", "/people/phone"), ("POST", "/people/phone/start"),
                             ("POST", "/people/phone/verify"), ("POST", "/people/contacts")):
            self.call(method, path, self.me, {}, expect=404)

    def test_new_profile_is_public_and_prompts_for_setup_until_saved(self):
        self.enterContext(patch.dict(os.environ, {"RIDER_SMTP_HOST":"localhost", "RIDER_SMTP_FROM":"rider@example.test"}))
        with patch.object(rider_discovery, "deliver_email") as sender:
            self.call("POST", "/account/start", self.me, {"kind":"email","contact":"new@example.test"})
            self.call("POST", "/account/verify", self.me, {"code":sender.call_args.args[1]})
        self.publish(self.audience, "viewer")
        profile = self.call("GET", "/registration", self.me)
        self.assertTrue(profile["profileSetupPending"])
        self.assertFalse(profile["required"])
        path = "/riders/" + profile["profileID"] + "/invite"
        self.assertIn(("rider-profile://open/" + profile["profileID"]).encode(),
                      self.call("GET", path, self.audience, raw=True))
        for query in ("@" + profile["username"], ""):
            people = self.call("POST", "/people/search", self.audience, {"query":query})["people"]
            self.assertIn(profile["profileID"], [p["id"] for p in people])
        self.assertEqual(self.call("POST", "/people/search", self.me, {"query":"@" + profile["username"]})["people"], [])
        self.call("PUT", "/me", self.me, dict(name="Test", username="new_rider", totals=self.totals))
        self.assertTrue(self.call("GET", "/registration", self.me)["profileSetupPending"])
        self.call("PUT", "/me", self.me, dict(name="Test", username="new_rider", totals=self.totals,
                  publicProfile=False, profileSetupComplete=True))
        self.assertFalse(self.call("GET", "/registration", self.me)["profileSetupPending"])
        self.assertEqual(self.call("POST", "/people/search", self.audience, {"query":"@new_rider"})["people"], [])
        self.call("GET", path, self.audience, expect=404)

    def test_email_code_creates_and_reopens_profile_without_registration(self):
        self.enterContext(patch.dict(os.environ, {"RIDER_SMTP_HOST":"localhost",
            "RIDER_SMTP_FROM":"rider@example.test", "RIDER_SMS_RU_API_ID":"unused"}))
        sender = self.enterContext(patch.object(rider_discovery, "deliver_email"))
        self.assertEqual(self.call("GET", "/account", self.me)["methods"], {"email":True})
        self.call("POST", "/account/start", self.me, {"kind":"phone","contact":"+12025550101"}, expect=400)
        self.call("POST", "/account/password-login", self.me, {}, expect=404)

        def request(device, address, intent="login"):
            self.call("POST", "/account/start", device, {"kind":"email","contact":address,"intent":intent})
            return sender.call_args.args[1]

        def verify(device, code, status=200):
            return self.call("POST", "/account/verify", device, {"code":code}, expect=status)

        address = "rider@example.test"
        code = request(self.me, address)
        verify(self.audience, code, 403)
        verify(self.me, str((int(code)+1)%1000000).zfill(6), 403)
        self.assertTrue(verify(self.me, code)["verified"])
        verify(self.me, code, 403)
        first = self.call("GET", "/registration", self.me)
        self.assertFalse(first["required"])
        self.assertTrue(first["verified"])

        self.now += 61
        verify(self.audience, request(self.audience, " Rider@Example.Test "))
        self.assertEqual(self.call("GET", "/registration", self.audience)["profileID"], first["profileID"])
        self.now += 61
        self.publish("c"*72, "other_rider")
        verify("c"*72, request("c"*72, address, "link"), 409)

    def test_post_mention_is_linked_to_publication_with_one_alert(self):
        self.publish(self.me, "sender")
        self.publish(self.audience, "dasha")
        bystander = "c" * 72
        self.publish(bystander, "bystander")
        post = str(UUID(int=112))
        body = {"id":post, "section":"journal", "caption":"Каталка с @Dasha и @dasha. @sender, kontakt@bystander.test"}
        for _ in range(2):
            self.call("PUT", "/posts/" + post, self.me, body)
        events = self.call("GET", "/people/alerts", self.audience)
        self.assertEqual([event["kind"] for event in events], ["mention"])
        self.assertEqual(self.call("GET", "/unread", self.audience)["activity"], 1)
        activity = self.call("GET", "/activity", self.audience)
        self.assertEqual([(event["kind"], event["postID"]) for event in activity], [("mention",post)])
        self.assertEqual(self.call("GET", "/people/alerts", bystander), [])
        self.assertEqual(self.call("GET", "/people/alerts", self.me), [])
        self.call("PUT", "/posts/" + post, self.me, dict(body, caption="Без упоминания"))
        self.assertEqual(self.call("GET", "/activity", self.audience), [])

    def test_apple_link_uses_stable_profile_and_revokes_all_devices_on_deletion(self):
        self.enterContext(patch.object(rider_identity, "apple_ready", return_value=True))
        verify = self.enterContext(patch.object(rider_identity, "apple_subject", return_value=("apple-subject", "Райдер", b"encrypted")))
        self.assertTrue(self.call("GET", "/account", self.me)["methods"]["apple"])
        owner = self.publish(self.me, "existing_rider")["mine"]["id"]
        recipient = self.publish("c" * 72, "another_rider")["mine"]["id"]
        post = str(UUID(int=310))
        self.call("PUT", "/posts/" + post, self.me, {"id": post, "section": "journal", "caption": "Каталка"})
        message = str(UUID(int=311))
        self.call("PUT", f"/messages/{recipient}/{message}", self.me, {"text": "Привет"})

        def start(device, intent):
            return self.call("POST", "/account/identity/start", device, {"provider": "apple", "intent": intent})

        def finish(device, challenge, expect=200):
            return self.call("POST", "/account/identity/finish", device,
                             {"provider": "apple", "state": challenge["state"]}, expect=expect)

        challenge = start(self.me, "link")
        finish(self.audience, challenge, 403)
        self.assertEqual(finish(self.me, challenge)["step"], "complete")
        self.assertEqual(verify.call_args.args[1], challenge["nonce"])
        finish(self.me, challenge, 403)
        finish(self.audience, start(self.audience, "login"))
        self.assertEqual(self.call("GET", "/registration", self.audience)["profileID"], owner)
        self.assertEqual(self.call("DELETE", "/account", self.audience, {"profileID": recipient}, expect=409)["error"], "account changed")
        for device in (self.audience, self.me):
            self.assertTrue(self.call("DELETE", "/account", device, {"profileID": owner})["deleted"])
            self.call("GET", "/registration", device, expect=410)
            self.call("PUT", "/me", device, {}, expect=410)
        self.call("GET", "/riders/existing_rider", "c" * 72, expect=404)
        self.assertEqual(self.call("GET", "/messages", "c" * 72), [])
        self.assertEqual(self.call("GET", "/feed/recommended", "c" * 72), [])
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db:
            self.assertEqual(db.execute("SELECT token FROM apple_revocations").fetchall(), [(b"encrypted",)])
            self.assertEqual(db.execute("SELECT count(*) FROM apple_credentials").fetchone()[0], 0)
            self.assertEqual(db.execute("SELECT count(*) FROM login_contacts").fetchone()[0], 0)
        finish("d" * 72, start("d" * 72, "login"), 503)
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db, \
                patch.object(rider_identity, "apple_cipher") as cipher, \
                patch.object(rider_identity, "apple_request", side_effect=[URLError("offline"), None]) as revoke:
            cipher.return_value.decrypt.return_value = b"test-refresh"
            rider_identity.revoke_pending(db)
            rider_identity.revoke_pending(db)
            self.assertEqual(revoke.call_count, 1)
            self.assertEqual(db.execute("SELECT count(*) FROM apple_revocations").fetchone()[0], 1)
            self.now += 301
            rider_identity.revoke_pending(db)
            revoke.assert_called_with("revoke", {"token": "test-refresh", "token_type_hint": "refresh_token"})
            self.assertEqual(db.execute("SELECT count(*) FROM apple_revocations").fetchone()[0], 0)
        new_device = "d" * 72
        finish(new_device, start(new_device, "login"))
        self.assertNotEqual(self.call("GET", "/registration", new_device)["profileID"], owner)

    def test_apple_identity_requires_signed_nonce_and_matching_exchange(self):
        import jwt
        from cryptography.fernet import Fernet
        from cryptography.hazmat.primitives.asymmetric import rsa

        signer = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        public_key = jwt.PyJWK.from_dict({**json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(signer.public_key())), "kid": "test-key"})
        self.enterContext(patch.object(rider_identity, "signing_keys", return_value=[public_key]))
        cipher = Fernet.generate_key().decode()
        self.enterContext(patch.dict(os.environ, {"RIDER_APPLE_CLIENT_ID": "test.rider", "RIDER_APPLE_TOKEN_KEY": cipher}))
        wall_time = int(datetime.now(timezone.utc).timestamp())
        claims = dict(iss=rider_identity.APPLE, aud="test.rider", sub="opaque-apple-id", nonce="correct",
                      iat=wall_time, exp=wall_time + 120)

        def token(**overrides):
            return jwt.encode(dict(claims, **overrides), signer, algorithm="RS256", headers={"kid": "test-key"})

        exchange = self.enterContext(patch.object(rider_identity, "apple_request", return_value={
            "id_token": token(), "refresh_token": "test-refresh"}))
        body = dict(code="test-code", identityToken=token(), name="Тест")
        for invalid in (token(nonce="wrong"), token(aud="wrong"), token(exp=wall_time - 60)):
            with self.assertRaises(ValueError):
                rider_identity.apple_subject(dict(body, identityToken=invalid), "correct")
        exchange.assert_not_called()
        subject, name, encrypted = rider_identity.apple_subject(body, "correct")
        self.assertEqual((subject, name), ("opaque-apple-id", "Тест"))
        self.assertEqual(Fernet(cipher.encode()).decrypt(encrypted), b"test-refresh")
        exchange.return_value["id_token"] = token(sub="different-user")
        with self.assertRaises(ValueError):
            rider_identity.apple_subject(body, "correct")

    def test_reports_and_blocks_are_scoped_to_the_member(self):
        author = self.publish(self.me, "material_author")["mine"]["id"]
        reader = self.publish(self.audience, "material_reader")["mine"]["id"]
        stranger = "c" * 72
        self.publish(stranger, "unrelated_rider")
        post, comment, message = (str(UUID(int=index)) for index in range(320, 323))
        story = str(UUID(int=323))
        self.call("PUT", "/posts/" + post, self.me, {"id": post, "section": "journal", "caption": "Каталка", "photo": "/9j/2Q=="})
        self.call("PUT", f"/posts/{post}/comments/{comment}", self.me, {"text": "О ветре"})
        self.call("PUT", "/stories/" + story, self.me, {"id": story, "caption": "История", "photo": "/9j/2Q=="})
        self.call("PUT", f"/messages/{reader}/{message}", self.me, {"text": "Привет"})
        report = dict(kind="message", subject=message, reason="abuse", detail="")
        self.call("POST", "/safety/reports", stranger, report, expect=404)
        self.call("POST", "/safety/reports", self.me, report, expect=404)
        for kind, key in (("message", message), ("profile", author), ("post", post), ("comment", comment), ("story", story)):
            for _ in range(2):
                self.assertTrue(self.call("POST", "/safety/reports", self.audience,
                                         dict(report, kind=kind, subject=key))["reported"])
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM rider_reports WHERE status='pending'").fetchone()[0], 5)
        self.call("PUT", "/follow/" + author, self.audience)
        self.call("PUT", "/safety/blocks/" + author, self.audience)
        self.assertEqual([member["id"] for member in self.call("GET", "/safety/blocks", self.audience)], [author])
        self.assertEqual(self.call("GET", "/safety/blocks", self.me), [])
        self.call("GET", "/riders/material_author", self.audience, expect=404)
        self.call("GET", "/riders/material_reader", self.me, expect=404)
        self.assertEqual(self.call("POST", "/people/search", self.audience, {"query": "material_author"})["people"], [])
        self.assertEqual(self.call("GET", "/stories", self.audience), [])
        self.assertEqual(self.call("GET", "/feed/recommended", self.audience), [])
        self.call("GET", f"/posts/{post}/photo", self.audience, expect=404)
        self.assertEqual(self.call("GET", "/messages", self.audience), [])
        self.call("PUT", f"/messages/{reader}/{UUID(int=324)}", self.me, {"text": "Заблокировано"}, expect=404)
        self.call("GET", "/riders/material_author", stranger)
        self.call("DELETE", "/safety/blocks/" + author, self.audience)
        self.call("GET", "/riders/material_author", self.audience)
        self.assertEqual(self.call("GET", "/riders/me/following", self.audience), [])

    def test_moderation_filters_writes_and_support_requires_real_configuration(self):
        rider = self.publish(self.me, "first_rider")["mine"]["id"]
        self.publish(self.audience, "second_rider")
        key = str(UUID(int=330))
        self.call("PUT", f"/messages/{rider}/{key}", self.audience, {"text": "I WILL KILL YOU"}, expect=422)
        self.call("PUT", f"/posts/{key}", self.me, {"id": key, "section": "journal", "caption": "Убью\u200b тебя"}, expect=422)
        self.call("PUT", f"/stories/{key}", self.me, {"id": key, "caption": "Убей себя", "photo": "/9j/2Q=="}, expect=422)
        self.call("GET", "/support", self.me, expect=503)
        filename = os.path.join(os.path.dirname(os.environ["RIDER_DB"]), "privacy.txt")
        with open(filename, "w", encoding="utf-8") as file:
            file.write("Проверка <script>")
        with patch.dict(os.environ, {"RIDER_SUPPORT_EMAIL": "help@rider.example", "RIDER_PRIVACY_FILE": filename}):
            self.assertIn(b"help@rider.example", self.call("GET", "/support", self.me, raw=True))
            self.assertIn(b"&lt;script&gt;", self.call("GET", "/privacy", self.me, raw=True))

    def test_demo_alert_delivery_and_preferences(self):
        recipient = self.publish(self.me, "recipient")["mine"]["id"]
        alpha = self.publish(self.audience, "alpha")["mine"]["id"]
        beta = self.publish("c"*72, "beta")["mine"]["id"]
        self.enterContext(patch.dict(os.environ, {"RIDER_DEMO_RECIPIENT_IDS":recipient,
                                                  "RIDER_DEMO_SENDER_IDS":",".join((alpha,beta))}))
        renamed = self.call("PUT", "/me", self.me,
                            dict(name="New nickname", username="new_recipient", totals=self.totals))["mine"]
        self.assertEqual(renamed["id"], recipient)
        newcomer = "d"*72
        self.publish(newcomer, "recipient")
        self.assertFalse(self.call("GET", "/people/demo/status", newcomer)["enabled"])
        self.assertTrue(self.call("GET", "/people/demo/status", self.me)["enabled"])
        self.publish(self.audience, "new_alpha")
        def tick(who): return self.call("POST", "/people/demo", who, {})
        self.assertFalse(tick(self.audience)["enabled"])
        self.assertTrue(tick(self.me)["enabled"])
        self.call("PUT", "/sos/device", self.me, {"token":"a"*64})
        prefs = dict.fromkeys(rider_discovery.ALERT_KINDS, True)
        self.call("PUT", "/people/preferences", self.me, dict(prefs, message=False, sos=False))
        fix = dict(latitude=1, longitude=2, accuracy=5, capturedAt=self.now)
        self.assertFalse(self.call("PUT", "/sos/receiver", self.me, dict(token="a"*64, location=fix))["enabled"])
        self.now += 22
        self.assertFalse(tick(self.me)["drill"])
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db:
            deliveries = []
            def send(*args):
                deliveries.append(args)
                return "accepted"
            rider_discovery.push_batch(db, send)
            self.assertFalse(deliveries)
            self.call("PUT", "/people/preferences", self.me, prefs)
            self.now += 25
            self.assertFalse(tick(self.me)["drill"])
            rider_discovery.push_batch(db, send)
            self.assertEqual([item[2] for item in deliveries], ["message"])
            self.now += 25
            self.assertTrue(tick(self.me)["drill"])
            self.assertFalse(tick(self.me)["drill"])
            self.assertEqual(db.execute("SELECT count(*) FROM sos_incidents").fetchone()[0], 0)
        events = self.call("GET", "/people/alerts", self.me)
        self.assertEqual([e["kind"] for e in events], ["message","message"])

    def test_registration_and_delivery_receipts(self):
        self.assertTrue(self.call("GET", "/registration", self.me)["required"])
        self.call("PUT", "/membership", self.me)
        self.assertTrue(self.call("GET", "/registration", self.me)["required"])
        a = self.call("PUT", "/registration", self.me,
                      dict(name="First Rider", username="first_rider", totals=self.totals))["mine"]
        self.assertTrue(a["profile"]["publicProfile"])
        self.assertTrue(a["profile"]["statsPublic"])
        self.assertFalse(self.call("GET", "/registration", self.me)["required"])
        b = self.publish(self.audience, "second_rider")["mine"]
        self.call("PUT", "/follow/" + b["id"], self.me)
        row = self.call("GET", "/activity/read", self.audience)
        self.assertEqual(row["items"][0]["kind"], "follow")
        self.assertEqual(self.call("GET", "/unread", self.audience)["activity"], 1)
        self.assertEqual(self.call("PUT", "/activity/read", self.audience, {"sequence": row["sequence"]})["activity"], 0)
        first = str(UUID(int=812))
        outgoing = "/messages/" + b["id"]
        incoming = "/messages/" + a["id"]
        sent = self.call("PUT", outgoing + "/" + first, self.me, {"text":"Hello!"})[0]
        self.assertFalse(sent["delivered"])
        self.assertFalse(sent["read"])
        self.assertEqual(self.call("GET", "/unread", self.audience)["threads"], {a["id"]:1})
        sent = self.call("GET", outgoing, self.me)[0]
        self.assertTrue(sent["delivered"])
        self.assertFalse(sent["read"])
        self.call("PUT", outgoing + "/read", self.me, {"messages":[first]})
        self.assertFalse(self.call("GET", outgoing, self.me)[0]["read"])
        self.assertEqual(self.call("PUT", incoming + "/read", self.audience, {"messages":[first]})["threads"], {})
        self.assertTrue(self.call("GET", outgoing, self.me)[0]["read"])
        self.call("PATCH", "/me", self.me, {"statsPublic":False})
        replay = self.call("PUT", "/registration", self.me, dict(name="Replay", username="first_rider",
                           totals=self.totals))["mine"]["profile"]
        self.assertFalse(replay["statsPublic"])

    def test_story_likes_and_viewer_list(self):
        self.publish(self.me, "author")
        avatar = "/9j/2Q=="
        viewer = self.call("PUT", "/me", self.audience, dict(
            name="Viewer", username="viewer", totals=self.totals, records=[], avatar=avatar))["mine"]
        key = str(UUID(int=815))
        path = "/stories/" + key
        self.call("PUT", path, self.me, dict(id=key, caption="", photo="/9j/2Q=="))
        self.call("PUT", path + "/seen", self.me)
        self.assertEqual(self.call("GET", path + "/viewers/0", self.me)["people"], [])
        self.call("GET", path + "/viewers/0", self.audience, expect=404)
        self.call("PUT", path + "/like", self.me, expect=403)
        for _ in range(2):
            self.assertEqual(self.call("PUT", path + "/like", self.audience), {"liked": True})
        item = self.call("GET", "/stories", self.audience)[0]
        self.assertTrue(item["liked"])
        self.assertTrue(item["seen"])
        people = self.call("GET", path + "/viewers/0", self.me)["people"]
        self.assertEqual([(row["person"]["id"], row["liked"]) for row in people], [(viewer["id"], True)])
        self.assertEqual(people[0]["person"]["avatar"], avatar)
        self.assertEqual(self.call("DELETE", path + "/like", self.audience), {"liked": False})
        self.assertFalse(self.call("GET", path + "/viewers/0", self.me)["people"][0]["liked"])
        self.now += 86400
        self.call("PUT", path + "/like", self.audience, expect=404)
        self.call("GET", path + "/viewers/0", self.me, expect=404)

    def test_story_viewer_preview_has_total_first_avatars_and_owner_privacy(self):
        self.publish(self.me, "preview_author")
        self.publish(self.audience, "preview_reader")
        key = str(UUID(int=807))
        path = "/stories/" + key
        self.call("PUT", path, self.me, dict(id=key, caption="", photo="/9j/2Q=="))
        self.call("PUT", path + "/seen", self.me)
        self.assertEqual(self.call("GET", path + "/viewers/preview", self.me)["total"], 0)
        viewers = [f"{member:064x}" for member in range(232, 200, -1)]
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db, db:
            for index, viewer in enumerate(viewers):
                db.execute("INSERT INTO profiles VALUES (?,?)",
                           (viewer, json.dumps(dict(name=f"Viewer {index}", avatar="/9j/2Q=="))))
                db.execute("INSERT INTO story_views VALUES (?,?)", (key, viewer))
        preview = self.call("GET", path + "/viewers/preview", self.me)
        self.assertEqual(preview["total"], len(viewers))
        self.assertEqual([item["person"]["id"] for item in preview["people"]], viewers[:3])
        self.assertTrue(all(item["person"]["avatar"] == "/9j/2Q==" for item in preview["people"]))
        first = self.call("GET", path + "/viewers/0", self.me)
        self.assertEqual(first["nextOffset"], 30)
        self.assertEqual([item["person"]["id"] for item in first["people"]], viewers[:30])
        tail = self.call("GET", path + "/viewers/30", self.me)
        self.assertEqual([item["person"]["id"] for item in tail["people"]], viewers[30:])
        self.assertIsNone(tail["nextOffset"])
        self.call("GET", path + "/viewers/preview", self.audience, expect=404)

    def test_stories_expire_and_voice_attachments_are_private(self):
        rider = self.publish(self.me, "author")["mine"]
        viewer = self.publish(self.audience, "viewer")["mine"]
        third = "c"*72
        self.publish(third, "third")
        story = str(UUID(int=813))
        path = "/stories/" + story
        post = dict(id=story, caption="Rider", photo="/9j/2Q==")
        self.call("PUT", path, self.me, post)
        self.call("PUT", path, self.me, post)
        items = self.call("GET", "/stories", self.audience)
        self.assertEqual(len(items),1)
        self.assertFalse(items[0]["seen"])
        self.assertEqual(self.call("GET", path + "/media", self.audience, raw=True), base64.b64decode(post["photo"]))
        self.call("PUT", path + "/seen", self.audience)
        self.assertTrue(self.call("GET", "/stories", self.audience)[0]["seen"])
        self.call("DELETE", path, third)
        self.assertEqual(len(self.call("GET", "/stories", self.audience)),1)
        self.now += 86400
        self.assertEqual(self.call("GET", "/stories", self.audience), [])
        self.call("GET", path + "/media", self.audience, expect=404)
        message = str(UUID(int=814))
        clip = bytes.fromhex("000000186674797069736f6d30303030")
        attachment = dict(filename="voice.m4a", contentType="audio/mp4", data=base64.b64encode(clip).decode())
        self.call("PUT", "/messages/" + viewer["id"] + "/" + message, self.me, {"text":"", "attachment":attachment})
        suffix = "/" + message + "/attachment"
        self.assertEqual(self.call("GET", "/messages/" + rider["id"] + suffix, self.audience, raw=True), clip)
        self.call("GET", "/messages/" + rider["id"] + suffix, third, expect=404)

    def test_photo_message_and_video_story_download_from_another_account(self):
        author = self.publish(self.me, "media_author")["mine"]
        recipient = self.publish(self.audience, "media_recipient")["mine"]
        third = "c" * 72
        self.publish(third, "other_viewer")
        photo = b"\xff\xd8\xff\xd9"
        cover = base64.b64encode(photo).decode()
        clip = bytes.fromhex("000000186674797069736f6d30303030")
        story = str(UUID(int=816))
        path = "/stories/" + story
        self.call("PUT", path, self.me, dict(id=story, caption="", photo=cover, video=base64.b64encode(clip).decode()))
        stories = self.call("GET", "/stories", self.audience)
        self.assertEqual([(item["id"], item["video"]) for item in stories], [(story, True)])
        self.assertEqual(self.call("GET", path + "/media", self.audience, raw=True), clip)

        message = str(UUID(int=817))
        photo_upload = dict(filename="Фото.jpg", contentType="image/jpeg", data=cover)
        self.call("PUT", f"/messages/{recipient['id']}/{message}", self.me, {"text": "", "attachment": photo_upload})
        conversation = f"/messages/{author['id']}"
        received = self.call("GET", conversation, self.audience)
        self.assertEqual(received[0]["attachment"]["contentType"], "image/jpeg")
        attachment = f"{conversation}/{message}/attachment"
        self.assertEqual(self.call("GET", attachment, self.audience, raw=True), photo)
        self.call("GET", attachment, third, expect=404)

    def test_message_reactions_are_private_idempotent_and_replaceable(self):
        first = self.publish(self.me, "first_reacts")["mine"]["id"]
        second = self.publish(self.audience, "second_reacts")["mine"]["id"]
        third = "c" * 72
        self.publish(third, "third_reacts")
        key = str(UUID(int=818))
        message = f"/messages/{second}/{key}"
        outgoing = message + "/reaction"
        incoming = f"/messages/{first}/{key}/reaction"
        self.call("PUT", message, self.me, {"text": "Привет"})
        self.call("PUT", outgoing, self.me, {"emoji": "текст"}, expect=400)
        self.call("PUT", outgoing, self.me, {"emoji": "😀😀"}, expect=400)
        for emoji in ("📌", "👩🏽‍💻", "🇪🇬", "9️⃣"):
            self.assertEqual(self.call("PUT", outgoing, self.me, {"emoji": emoji}),
                             [{"emoji": emoji, "count": 1, "mine": True}])
        self.call("PUT", incoming, third, {"emoji": "❤️"}, expect=404)
        self.call("DELETE", incoming, third, expect=404)
        mine = [{"emoji": "❤️", "count": 1, "mine": True}]
        for _ in range(2):
            self.assertEqual(self.call("PUT", outgoing, self.me, {"emoji": "❤️"}), mine)
        self.assertEqual(self.call("GET", f"/messages/{first}", self.audience)[0]["reactions"],
                         [{"emoji": "❤️", "count": 1, "mine": False}])
        self.assertEqual(self.call("PUT", incoming, self.audience, {"emoji": "❤️"})[0]["count"], 2)
        self.assertEqual(self.call("PUT", outgoing, self.me, {"emoji": "😂"}),
                         [{"emoji": "❤️", "count": 1, "mine": False}, {"emoji": "😂", "count": 1, "mine": True}])
        self.assertEqual(self.call("DELETE", incoming, self.audience), [{"emoji": "😂", "count": 1, "mine": False}])
        self.assertEqual(self.call("DELETE", outgoing, self.me), [])

    def test_private_favorites_replies_forwarding_pins_and_message_deletion(self):
        first = self.publish(self.me, "chat_author")["mine"]["id"]
        second = self.publish(self.audience, "chat_recipient")["mine"]["id"]
        third = "c" * 72
        self.publish(third, "chat_stranger")
        source, reply, forwarded, saved_post = (str(UUID(int=i)) for i in range(920, 924))
        outgoing, incoming = f"/messages/{second}", f"/messages/{first}"
        own_chat = f"/messages/{second}"
        photo = b"\xff\xd8\xff\xd9"
        attachment = dict(filename="ride.jpg", contentType="image/jpeg", data=base64.b64encode(photo).decode())
        self.call("PUT", f"{outgoing}/{source}", self.me, {"text": "Каталка", "attachment": attachment})
        reply_payload = {"text": "Класс!", "replyTo": source}
        self.call("PUT", f"{own_chat}/{reply}", self.audience, reply_payload, expect=404)
        for _ in range(2):
            rows = self.call("PUT", f"{incoming}/{reply}", self.audience, reply_payload)
            quote = next(row["reply"] for row in rows if row["id"] == reply)
            self.assertEqual((quote["id"], quote["text"], quote["mine"]), (source, "Каталка", False))
        self.call("PUT", f"{incoming}/{source}/pin", self.audience)
        for _ in range(2):
            self.call("PUT", f"{outgoing}/{reply}/pin", self.me)
        for path, account in ((incoming, self.audience), (outgoing, self.me)):
            rows = self.call("GET", path, account)
            self.assertEqual([row["id"] for row in rows if row["pinned"]], [source, reply])
        self.call("DELETE", f"{incoming}/{reply}/pin", self.audience)
        self.assertEqual([row["id"] for row in self.call("GET", outgoing, self.me) if row["pinned"]], [source])

        forward_path = f"{incoming}/{source}/forward"
        payload = {"recipient": second, "id": forwarded}
        self.call("PUT", forward_path, third, payload, expect=404)
        self.call("PATCH", "/me", self.audience, {"publicProfile": False})
        for _ in range(2):
            self.call("PUT", forward_path, self.audience, payload)
        saved = self.call("GET", own_chat, self.audience)
        self.assertEqual([(row["id"], row["forwarded"]) for row in saved], [(forwarded, True)])
        self.assertEqual(self.call("GET", f"{own_chat}/{forwarded}/attachment", self.audience, raw=True), photo)
        self.call("GET", f"{own_chat}/{forwarded}/attachment", third, expect=404)
        self.call("GET", f"{own_chat}/{forwarded}/attachment", self.me, expect=404)
        self.assertNotIn(second, self.call("GET", "/unread", self.audience)["threads"])
        self.assertNotIn(second, [peer["id"] for peer in self.call("GET", "/messages", self.audience)])

        post = str(UUID(int=924))
        self.call("PUT", f"/posts/{post}", self.me, dict(id=post, caption="Ветер", photo="/9j/2Q=="))
        saved = self.call("PUT", f"{own_chat}/{saved_post}", self.audience, {"text": "", "postID": post})
        self.assertEqual(next(row for row in saved if row["id"] == saved_post)["postID"], post)

        self.call("DELETE", f"{incoming}/{source}", self.audience, expect=403)
        rows = self.call("PUT", f"{incoming}/{source}/hide", self.audience)
        self.assertEqual([row["id"] for row in rows], [reply])
        self.assertFalse(rows[0]["reply"]["available"])
        self.call("GET", f"{incoming}/{source}/attachment", self.audience, expect=404)
        self.assertTrue(next(row["reply"]["available"] for row in self.call("GET", outgoing, self.me) if row["id"] == reply))
        self.call("DELETE", f"{outgoing}/{source}", self.me)
        remaining = self.call("GET", incoming, self.audience)
        self.assertFalse(remaining[0]["reply"]["available"])
        self.assertFalse(any(row["pinned"] for row in remaining))
        self.assertEqual(self.call("GET", f"{own_chat}/{forwarded}/attachment", self.audience, raw=True), photo)
        self.call("PUT", f"{own_chat}/{forwarded}/hide", self.audience)
        self.call("GET", f"{own_chat}/{forwarded}/attachment", self.audience, expect=404)

    def test_chat_removal_is_private_and_new_messages_reopen_it(self):
        mine = self.publish(self.me, "inbox_author")["mine"]["id"]
        other = self.publish(self.audience, "inbox_recipient")["mine"]["id"]
        incoming, outgoing = f"/messages/{mine}", f"/messages/{other}"
        old, fresh = (str(UUID(int=i)) for i in (925, 926))
        self.call("PUT", f"{outgoing}/{old}", self.me, {"text": "Первое"})
        unread = self.call("DELETE", incoming, self.audience)
        self.assertEqual(unread["threads"], {})
        self.assertEqual(self.call("GET", "/messages", self.audience), [])
        self.assertEqual(self.call("GET", incoming, self.audience), [])
        self.assertEqual([message["id"] for message in self.call("GET", outgoing, self.me)], [old])
        self.call("PUT", f"{outgoing}/{fresh}", self.me, {"text": "Новое"})
        self.assertEqual([message["id"] for message in self.call("GET", incoming, self.audience)], [fresh])
        self.assertEqual([person["id"] for person in self.call("GET", "/messages", self.audience)], [mine])

    def test_earlier_favorites_page_uses_stable_cursor_and_is_private(self):
        owner = self.publish(self.me, "saved_owner")["mine"]["id"]
        self.publish(self.audience, "other_reader")
        favorites = f"/messages/{owner}"
        messages = [str(UUID(int=950+i)) for i in range(125)]
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db, db:
            db.executemany("INSERT INTO direct_messages VALUES (?,?,?,?,?,NULL)",
                           ((key, owner, owner, self.now, str(index)) for index, key in enumerate(messages)))
            db.execute("INSERT INTO message_pins VALUES (?,?,?)", (owner, owner, messages[0]))
        self.call("PUT", f"{favorites}/{messages[1]}/pin", self.me)
        recent = self.call("GET", favorites, self.me)
        self.assertEqual(len(recent), 102)
        self.assertEqual([row["id"] for row in recent if row["pinned"]], messages[:2])
        self.assertEqual([row["id"] for row in recent[-100:]], messages[25:])
        cursor = {k: recent[2][k] for k in ("id", "createdAt")}
        before = self.call("POST", favorites + "/history", self.me, cursor)
        self.assertEqual([row["id"] for row in before], messages[:25])
        self.call("POST", favorites + "/history", self.audience, cursor, expect=404)
        self.assertEqual(self.call("POST", favorites + "/earlier", self.audience, cursor), [])
        self.call("DELETE", f"{favorites}/{messages[0]}/pin", self.me)
        self.assertEqual([row["id"] for row in self.call("GET", favorites, self.me) if row["pinned"]], [messages[1]])
        self.call("PUT", f"{favorites}/{messages[1]}/hide", self.me)
        self.assertFalse(any(row["pinned"] for row in self.call("GET", favorites, self.me)))

    def test_chat_history_contains_only_its_visible_messages(self):
        owner = self.publish(self.me, "earlier_author")["mine"]["id"]
        peer = self.publish(self.audience, "earlier_peer")["mine"]["id"]
        other = "c" * 72
        self.publish(other, "earlier_stranger")
        first, last = (str(UUID(int=i)) for i in (1080, 1081))
        self.call("PUT", f"/messages/{peer}/{first}", self.me, {"text": "Первое"})
        cursor_message = self.call("PUT", f"/messages/{owner}/{last}", self.audience, {"text": "Последнее"})[-1]
        cursor = {k: cursor_message[k] for k in ("id", "createdAt")}
        path = f"/messages/{peer}/earlier"
        self.assertEqual([row["id"] for row in self.call("POST", path, self.me, cursor)], [first])
        self.assertEqual(self.call("POST", path, other, cursor), [])
        self.call("PUT", f"/messages/{peer}/{first}/hide", self.me)
        self.assertEqual(self.call("POST", path, self.me, cursor), [])
        self.assertEqual([row["id"] for row in self.call("POST", f"/messages/{owner}/earlier", self.audience, cursor)], [first])

    def test_top_filters_apply_before_picking_each_riders_best_ride(self):
        first = self.publish(self.me, "first_jumper")["mine"]["id"]
        spectator = self.publish(self.audience, "reader")["mine"]["id"]
        other = "c" * 72
        third = self.publish(other, "third_jumper")["mine"]["id"]
        spot, other_spot, point = (str(UUID(int=i)) for i in range(930, 933))
        day_start = self.now - 86400
        local_ride = dict(self.ride, spot="Лагуна", spotID=point, height=6, kite="CORE XR7 · 9,5 м²")
        records = [
            local_ride,
            dict(local_ride, id=str(UUID(int=933)), spotID=other_spot, height=15),
            dict(local_ride, id=str(UUID(int=934)), height=16, kite="CORE XR6 · 10 m2"),
            dict(local_ride, id=str(UUID(int=935)), height=17, startedAt=day_start-1),
        ]
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db, db:
            db.execute("INSERT INTO follows VALUES (?,?)", (spectator, first))
            service.replace_records(db, first, service.score_rows(records))
            service.replace_records(db, third, service.score_rows([dict(local_ride, height=19)]))
        selector = dict(ids=[spot, point], names=["Лагуна"])
        filters = dict(metric="height", withMyPlace=True, filtersVersion=2, followingOnly=True,
                       countrySpots=selector, spotGroup=selector, kiteBrand="core", kiteModel="Core XR7",
                       kiteSize=9.5, startAt=day_start, endAt=self.now)
        result = self.call("POST", "/tops", self.audience, filters)
        self.assertEqual(result["filtersVersion"], 2)
        self.assertEqual([(row["id"], row["height"], row["position"]) for row in result["leaders"]], [(first, 6, 1)])
        self.assertIsNone(result["myPlace"])
        worldwide = self.call("POST", "/tops", self.audience, dict(filters, followingOnly=False))
        self.assertEqual([row["id"] for row in worldwide["leaders"]], [third, first])
        brand_only = self.call("POST", "/tops", self.audience, dict(filters, kiteModel=None, kiteSize=None))
        self.assertEqual(brand_only["leaders"][0]["height"], 16)
        rank = self.call("POST", "/tops", self.audience, dict(metric="rank", season=2026, followingOnly=True))
        self.assertEqual([row["id"] for row in rank], [first])
        self.call("PATCH", "/me", self.me, {"recordsPublic": False})
        self.assertEqual(self.call("POST", "/tops", self.audience, filters)["leaders"], [])

    def test_demo_database_is_repeatable_and_exercises_privacy(self):
        def picture(*args, **kwargs):
            return b"\xff\xd8\xff\xd9"

        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db:
            rider_demo.seed(db, now=self.now, render=picture)
            self.publish(self.me, "demo_tester")
            for _ in range(2):
                rider_demo.seed(db, now=self.now, viewer="demo_tester", render=picture)
            self.assertEqual(db.execute("SELECT count(*) FROM direct_messages").fetchone()[0], 3)
            self.assertEqual(db.execute("SELECT count(*) FROM posts").fetchone()[0], len(rider_demo.POSTS))
        public = self.call("GET", "/riders/demo_vika", self.me)
        self.assertEqual(len(public["rides"]), 12)
        self.assertTrue(public["posts"])
        self.assertGreater(public["points"], 0)
        self.assertTrue(self.call("GET", "/riders/demo_lesha", self.me)["rider"]["profile"]["recordsPublic"])
        self.assertFalse(self.call("GET", "/riders/demo_mira", self.me)["rider"]["profile"]["recordsPublic"])
        private = self.call("GET", "/riders/demo_anya", self.me)
        self.assertFalse(private["rider"]["profile"]["publicProfile"])
        self.assertEqual(private["posts"], [])
        self.assertEqual(len(self.call("GET", "/stories", self.me)), 3)
        vika = rider_demo.identity("demo_vika")
        self.assertEqual(self.call("GET", f"/messages/{vika}", self.me)[0]["reactions"],
                         [{"emoji": "😊", "count": 1, "mine": False}])
        with closing(sqlite3.connect(":memory:")) as existing:
            existing.execute("CREATE TABLE profiles(id TEXT)")
            with self.assertRaises(ValueError):
                rider_demo.seed(existing, now=self.now, render=picture)

    def test_private_registered_rider_follows_and_activity_can_be_cleared(self):
        rider = self.call("PUT", "/me", self.me, dict(name="Private", username="private_rider",
                          totals=self.totals, publicProfile=False))["mine"]
        target = self.publish(self.audience, "public_rider")["mine"]
        unused = "c" * 72
        self.call("PUT", "/membership", unused)
        path = "/follow/" + target["id"]
        self.call("PUT", path, unused, expect=403)
        self.assertTrue(self.call("PUT", path, self.me)["following"])
        self.assertTrue(self.call("GET", "/riders/" + target["id"], self.me)["rider"]["following"])
        self.assertFalse(self.call("DELETE", path, self.me)["following"])
        self.call("PATCH", "/me", self.me, {"publicProfile":True})
        self.call("PUT", path, self.me)
        item = self.call("GET", "/activity/read", self.audience)["items"][0]
        self.call("PUT", "/activity/hide", self.audience, {"id":item["id"]})
        self.assertEqual(self.call("GET", "/activity", self.audience), [])
        self.call("DELETE", path, self.me)
        self.now += 1
        self.call("PUT", path, self.me)
        self.assertEqual(len(self.call("GET", "/activity", self.audience)),1)
        self.call("DELETE", "/activity", self.audience)
        self.assertEqual(self.call("GET", "/activity", self.audience), [])
        self.assertEqual(self.call("GET", "/unread", self.audience)["activity"],0)
        self.call("DELETE", path, self.me)
        self.now += 1
        self.call("PUT", path, self.me)
        self.assertEqual(len(self.call("GET", "/activity", self.audience)),1)

    def test_sos_can_be_closed_and_started_again_and_demo_is_isolated(self):
        tester = self.publish(self.me, "local_tester")["mine"]["id"]
        self.publish(self.audience, "rider_nearby")
        coords = dict(latitude=45, longitude=33, accuracy=10, capturedAt=self.now)
        self.call("PUT", "/sos/receiver", self.audience, dict(token="a1"*32, location=coords))
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db:
            rider_sos.worker_batch(db,None)
        first = str(UUID(int=952))
        second = str(UUID(int=953))
        self.call("POST", "/sos", self.me, dict(id=first, name="Rider", location=coords))
        close = "/sos/" + first + "/close"
        self.call("PUT", close, self.audience, expect=404)
        self.assertTrue(self.call("PUT", close, self.me)["closed"])
        self.assertEqual(self.call("GET", "/sos/inbox", self.audience), [])
        self.call("PUT", "/sos/"+first+"/decision", self.audience, {"action":"accept"}, expect=404)
        self.assertFalse(self.call("POST", "/sos", self.me, dict(id=second, name="Rider", location=coords))["closed"])
        with patch.dict(os.environ, {"RIDER_DEMO_RECIPIENT_IDS":tester}):
            self.assertTrue(self.call("GET", "/people/demo/status", self.me)["enabled"])
            self.call("POST", "/people/demo/sos", self.audience, {}, expect=403)
            self.assertTrue(self.call("POST", "/people/demo/sos", self.me, {})["drill"])
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM sos_incidents").fetchone()[0],2)

    def test_delete_gallery_post_preserves_adjacent_posts(self):
        self.publish(self.me, "gallery_owner")
        self.publish(self.audience, "viewer")
        identifiers = [str(UUID(int=700+i)) for i in range(4)]
        for index, post in enumerate(identifiers, start=1):
            self.call("PUT", "/posts/" + post, self.me,
                      dict(id=post, caption=f"Post {index}", photo="/9j/2Q=="))
            self.now += 1
        self.assertEqual(
            [entry["post"]["id"] for entry in self.call("GET", "/riders/me", self.me)["posts"]],
            identifiers[::-1],
        )
        target = "/posts/" + identifiers[2]
        self.call("DELETE", target, self.audience)
        self.call("GET", target + "/details", self.me)
        self.call("DELETE", target, self.me)
        self.call("DELETE", target, self.me)
        self.call("GET", target + "/details", self.me, expect=404)
        self.assertEqual(
            [entry["post"]["id"] for entry in self.call("GET", "/riders/me", self.me)["posts"]],
            [identifiers[3], identifiers[1], identifiers[0]],
        )

    def test_journal_video_privacy_and_idempotent_publish(self):
        rider = self.publish(self.me, "author")["mine"]
        self.publish(self.audience, "viewer")
        note = str(UUID(int=700))
        path = "/posts/" + note
        self.call("PUT", path, self.me, dict(id=note, caption="   ", section="journal"), expect=400)
        self.call("PUT", path, self.me, dict(id=note, caption="Тест"), expect=400)
        self.call("PUT", path, self.me, dict(id=note, caption="Текст заметки", section="journal"))
        self.call("PUT", path, self.me, dict(id=note, caption="Текст заметки", section="journal"))
        items = self.call("GET", "/riders/" + rider["id"], self.me)["posts"]
        self.assertEqual(len(items), 1)
        self.assertFalse(items[0]["post"]["hasCover"])
        self.assertEqual(items[0]["post"]["section"], "journal")
        self.assertNotIn(b"<img", self.call("GET", path + "/view", self.audience, raw=True))
        self.call("GET", path + "/photo", self.audience, expect=404)

        clip = bytes.fromhex("000000186674797069736f6d30303030")
        video = str(UUID(int=701))
        video_path = "/posts/" + video
        content = dict(id=video, caption="", photo="/9j/2Q==", video=base64.b64encode(clip).decode())
        self.call("PUT", video_path, self.me, dict(content, video="c2NyaXB0"), expect=400)
        self.call("PUT", video_path, self.me, content)
        self.call("PUT", video_path, self.audience, content, expect=409)
        self.assertEqual(self.call("GET", video_path + "/video", self.audience, raw=True), clip)
        captured = []
        response = service.application(dict(REQUEST_METHOD="GET", PATH_INFO=video_path + "/video", HTTP_RANGE="bytes=4-7"),
                                       lambda status, headers: captured.append((status, dict(headers))))
        self.assertEqual(b"".join(response), b"ftyp")
        self.assertEqual(captured[0][0], "206 Partial Content")
        self.assertEqual(captured[0][1]["Content-Range"], f"bytes 4-7/{len(clip)}")
        self.call("PATCH", "/me", self.me, {"publicProfile":False})
        self.call("GET", video_path + "/video", self.audience, expect=404)

    def test_comment_likes_and_complete_shaka_list(self):
        self.publish(self.me, "author")
        tokens = [letter * 72 for letter in "bcde"]
        people = [self.publish(token, "rider_" + token[0])["mine"]["id"] for token in tokens]
        identifier = str(UUID(int=710))
        post = "/posts/" + identifier
        self.call("PUT", post, self.me, dict(id=identifier, caption="Фото", photo="/9j/2Q=="))
        for token in tokens:
            self.now += 1
            preview = self.call("PUT", post + "/shaka", token)
        self.assertEqual((preview["total"], len(preview["people"])), (4, 3))
        full = self.call("GET", post + "/shakas/0", self.me)
        self.assertEqual({person["id"] for person in full["people"]}, set(people))
        self.assertEqual(self.call("GET", post + "/shakas/3", self.me)["people"][0]["id"], people[0])
        comment = post + "/comments/" + str(UUID(int=711))
        self.call("PUT", comment, tokens[0], {"text":"Круто!"})
        for _ in range(2):
            updated = self.call("PUT", comment + "/like", tokens[1])
        self.assertEqual((updated[0]["likes"], updated[0]["liked"]), (1, True))
        other = self.call("GET", post + "/comments", tokens[2])[0]
        self.assertEqual((other["likes"], other["liked"]), (1, False))
        self.call("PUT", comment + "/like", tokens[2])
        found = self.call("GET", comment + "/like/0", tokens[1])
        self.assertEqual((found["total"], found["mine"], [r["id"] for r in found["people"]]),
                         (2, True, [people[2], people[1]]))
        self.assertEqual(self.call("GET", comment + "/like/1", self.me)["people"][0]["id"], people[1])
        self.call("PATCH", "/me", tokens[2], {"publicProfile": False})
        found = self.call("GET", comment + "/like/0", self.me)
        self.assertEqual((found["total"], found["mine"], [r["id"] for r in found["people"]]),
                         (1, False, [people[1]]))
        self.call("GET", post + "/comments/" + str(UUID(int=712)) + "/like/0", self.me, expect=404)
        self.call("PUT", post + "/comments/" + str(UUID(int=712)) + "/like", tokens[1], expect=404)
        self.assertEqual(self.call("DELETE", comment + "/like", tokens[1])[0]["likes"], 0)

    def test_post_interaction_endpoints(self):
        rider = self.publish(self.me, "rider")["mine"]
        self.publish(self.audience, "viewer")
        post = str(UUID(int=2))
        path = "/posts/" + post
        self.call("PUT", path, self.me, dict(id=post, caption="Каталка", photo="/9j/2Q=="))
        self.assertEqual(len(self.call("GET", "/feed/recommended", self.audience)), 1)
        self.assertTrue(self.call("PUT", path + "/shaka", self.audience)["mine"])
        comment = str(UUID(int=3))
        self.call("PUT", path + "/comments/" + comment, self.audience, {"text": "Отличная каталка"})
        self.assertEqual(len(self.call("GET", path + "/comments", self.me)), 1)
        summary = self.call("GET", path + "/details", self.me)["commentSummary"]
        self.assertEqual(summary["total"], 1)
        self.assertEqual(summary["preview"]["text"], "Отличная каталка")
        self.call("PUT", path + "/repost", self.audience, {"id": str(UUID(int=4))})
        self.assertEqual(len(self.call("GET", "/feed/my-reposts", self.audience)), 1)
        self.assertEqual(self.call("GET", path + "/details", self.me)["reaction"]["total"], 1)
        self.assertTrue(self.call("GET", "/activity", self.me))
        message = str(UUID(int=5))
        sent = self.call("PUT", "/messages/" + rider["id"] + "/" + message, self.audience,
                         {"text": "Look", "postID": post})
        self.assertEqual(len(sent), 1)
        self.assertEqual(sent[0]["sharedPost"]["post"]["caption"], "Каталка")
        self.assertEqual(sent[0]["sharedPost"]["authorID"], rider["id"])
        self.assertEqual(len(self.call("GET", "/messages", self.me)), 1)
        self.call("DELETE", path, self.me)
        self.assertEqual(self.call("GET", "/feed/my-reposts", self.audience), [])


    def test_profile_visibility_hides_data_without_deleting_relationships(self):
        viewer = self.call("PUT", "/me", self.audience, dict(
            name="Wave", username="viewer", totals=self.totals, avatar="/9j/2Q=="))["mine"]
        record = dict(id=str(UUID(int=100)), startedAt=self.now - 60, height=5.2, airtime=3.1, distance=19)
        rider = self.call("PUT", "/me", self.me, dict(
            name="Rider", username="rider", totals=self.totals, records=[record]))["mine"]
        self.call("PUT", "/follow/" + rider["id"], self.audience)
        self.call("PUT", "/statistics", self.me, dict(generatedAt=self.now, update=dict(year=2026,
                  rides=[self.ride], totals=self.totals, records=[record], secrets=["height3"],
                  publicRides=[dict(record, seconds=900, jumps=2, windMS=7, windDirection=315, spot="Example", kite="Kite", board="Board", heightSum=8.3, latitude=1, longitude=2)])))
        post = str(UUID(int=101))
        path = "/posts/" + post
        self.call("PUT", path, self.me, dict(id=post, caption="Ветер", photo="/9j/2Q=="))
        comment = "/comments/" + str(UUID(int=102))
        row = self.call("PUT", path + comment, self.audience, {"text": "Здорово!"})[0]
        self.assertEqual((row["authorID"], row["username"], row["avatar"]), (viewer["id"], "viewer", "/9j/2Q=="))
        profile_path = "/riders/" + rider["id"]
        for metric in ("height", "airtime", "distance", "rank"):
            with self.subTest(metric=metric):
                ranking = self.call("POST", "/tops", self.audience, {
                    "metric": metric, "season": 2026, "withMyPlace": True})
                leader_id = ranking["leaders"][0]["id"]
                self.assertEqual(leader_id, rider["id"])
                ranked_profile = self.call("GET", "/riders/" + leader_id, self.audience)
                self.assertEqual(ranked_profile["rider"]["id"], leader_id)
                self.assertEqual(ranked_profile["rides"][0]["seconds"], 900)
        page = self.call("GET", profile_path, self.audience)
        self.assertEqual(page["points"], 165)
        self.assertEqual(page["distance"], 19)
        self.assertEqual(page["rides"][0]["seconds"], 900)
        self.assertEqual(page["rides"][0]["windDirection"], 315)
        self.assertNotIn("latitude", page["rides"][0])
        self.assertEqual(page["rider"]["profile"]["secrets"], ["height3"])
        self.assertEqual(page["posts"][0]["post"]["id"], post)
        self.assertEqual(self.call("GET", "/riders/rider/followers", self.audience)[0]["id"], viewer["id"])
        self.assertEqual(self.call("GET", "/riders/me/following", self.audience)[0]["id"], rider["id"])
        thread = "/messages/" + rider["id"]
        self.call("PUT", thread + "/" + str(UUID(int=103)), self.audience, {"text": "", "postID": post})

        self.call("PATCH", "/me", self.me, {"statsPublic": False})
        self.assertEqual(self.call("GET", "/statistics", self.me)["statsPublic"], False)
        page = self.call("GET", profile_path, self.audience)
        self.assertEqual(page["points"], 165)
        self.assertEqual(page["distance"], 19)
        self.assertNotIn("rides", page)
        self.assertEqual(page["rider"]["profile"]["secrets"], ["height3"])
        self.assertEqual(page["rider"]["profile"]["totals"], self.totals)
        self.assertEqual(len(page["posts"]), 1)
        self.assertEqual(page["sessionRecords"][0]["height"], 5.2)
        self.assertTrue(set(page["sessionRecords"][0]).isdisjoint({"spot", "board", "windMS", "windDirection", "kite", "heightSum"}))
        self.assertEqual(self.call("POST", "/tops", self.audience, {"metric": "height"})[0]["id"], rider["id"])
        self.assertEqual(self.ranking(2026)[0]["points"], 165)

        self.call("PATCH", "/me", self.me, {"publicProfile": False})
        self.call("PUT", "/me", self.me, dict(name="Renamed", username="rider", totals=self.totals))
        self.assertFalse(self.call("GET", "/me", self.me)["mine"]["profile"]["publicProfile"])
        closed = self.call("GET", "/riders/rider", self.audience)
        self.assertEqual(closed["points"], 165)
        self.assertEqual(closed["posts"], [])
        self.assertNotIn("rides", closed)
        for suffix in ("details", "comments", "view", "photo"):
            self.call("GET", path + "/" + suffix, self.audience, expect=404)
        self.assertEqual(self.call("GET", "/feed/following", self.audience), [])
        self.assertIsNone(self.call("GET", thread, self.audience)[0]["sharedPost"])
        self.assertEqual(self.call("GET", "/riders/me/following", self.audience), [])
        self.call("PATCH", "/me", self.me, {"publicProfile": True, "statsPublic": True})
        page = self.call("GET", "/riders/rider", self.audience)
        self.assertEqual(page["rider"]["profile"]["name"], "Renamed")
        self.assertTrue(page["rider"]["following"])
        self.assertEqual(page["points"], 165)
        self.assertEqual(self.call("GET", thread, self.audience)[0]["sharedPost"]["post"]["caption"], "Ветер")


    def test_reply_links_and_alerts(self):
        self.publish(self.me, "author")
        self.publish(self.audience, "visitor")
        other = "c" * 72
        self.publish(other, "third")
        post = str(UUID(int=21))
        path = "/posts/" + post
        self.call("PUT", path, self.me, dict(id=post, caption="Test", photo="/9j/2Q=="))
        parent, reply = str(UUID(int=22)), str(UUID(int=23))
        self.call("PUT", path + "/comments/" + parent, self.audience, {"text": "Hello"})
        payload = {"text": "A reply", "replyTo": parent}
        for _ in range(2):
            rows = self.call("PUT", path + "/comments/" + reply, other, payload)
            self.assertEqual(rows[-1]["replyName"], "visitor")
        events = self.call("GET", "/activity", self.audience)
        self.assertEqual([(e["kind"], e["postID"]) for e in events], [("reply", post)])
        self.assertEqual(len(self.call("GET", path + "/comments", self.me)), 2)
        self.call("PUT", path + "/comments/" + reply, other, {"text": "Change target"}, expect=409)
        second = str(UUID(int=24))
        self.call("PUT", "/posts/" + second, self.me, dict(id=second, caption="", photo="/9j/2Q=="))
        self.call("PUT", "/posts/" + second + "/comments/" + str(UUID(int=25)), other, payload, expect=404)
        own = str(UUID(int=26))
        self.call("PUT", path + "/comments/" + own, self.me, {"text": "Question"})
        self.call("PUT", path + "/comments/" + str(UUID(int=27)), self.audience, {"text": "Answer", "replyTo": own})
        self.assertEqual([e["kind"] for e in self.call("GET", "/activity", self.me)].count("reply"), 1)
        self.call("DELETE", path + "/comments/" + reply, other)
        self.assertEqual(self.call("GET", "/activity", self.audience), [])

    def test_comment_replies_stay_under_parent_and_load_old_ancestors(self):
        author = self.publish(self.me, "author")["mine"]["id"]
        self.publish(self.audience, "reader")
        post = str(UUID(int=2800))
        path = "/posts/" + post
        self.call("PUT", path, self.me, dict(id=post, caption="Каталка", photo="/9j/2Q=="))
        thread = path + "/comments"
        parent, unrelated, reply, deeper = [str(UUID(int=index)) for index in range(2801, 2805)]
        self.call("PUT", thread + "/" + parent, self.me, {"text": "Первый комментарий"})
        self.now += 1
        self.call("PUT", thread + "/" + unrelated, self.me, {"text": "Другая ветка"})
        self.now += 1
        posted = self.call("PUT", thread + "/" + reply, self.audience, {"text": "Ответ", "replyTo": parent})
        self.assertEqual([comment["id"] for comment in posted], [parent, reply, unrelated])
        self.now += 1
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db, db:
            db.executemany("INSERT INTO post_comments VALUES (?,?,?,?,?)",
                           ((str(UUID(int=3000+i)), post, author, self.now + i, "Новый комментарий") for i in range(100)))
        self.now += 101
        self.call("PUT", thread + "/" + deeper, self.me, {"text": "Ответ на ответ", "replyTo": reply})
        rows = self.call("GET", thread, self.audience)
        self.assertEqual([comment["id"] for comment in rows[:3]], [parent, reply, deeper])
        self.assertEqual(rows[2]["replyTo"], reply)
        self.assertEqual(len(rows), 102)
        self.call("DELETE", thread + "/" + reply, self.audience)
        rows = self.call("GET", thread, self.me)
        self.assertIsNone(next(row for row in rows if row["id"] == deeper)["replyTo"])

    def test_private_member_placement_outside_public_fifty(self):
        for _ in range(2):
            self.call("PUT", "/membership", self.me)
        me = self.call("GET", "/me", self.me)["mine"]["id"]
        with closing(sqlite3.connect(os.environ["RIDER_DB"])) as db, db:
            for i in range(60):
                key = f"{i:064x}"
                db.execute("INSERT INTO profiles VALUES (?,?)", (key, json.dumps(dict(
                    name=str(i), publicProfile=False, statsPublic=False, totals=self.totals))))
                db.execute("INSERT INTO season_scores VALUES (?,?,?,?)", (key, 2026, 100+i, self.now))
                service.replace_records(db, key, service.score_rows([dict(self.ride, height=3+i)]))
            service.replace_records(db, me, service.score_rows([dict(self.ride, height=1)]))
        for query in (dict(metric="height"), dict(metric="rank", season=2026)):
            result = self.call("POST", "/tops", self.me, dict(query, withMyPlace=True))
            self.assertEqual(len(result["leaders"]), 50)
            self.assertEqual(result["myPlace"], 61)
            self.assertNotIn(me, [row["id"] for row in result["leaders"]])
        scoped = self.call("POST", "/tops", self.me, dict(metric="height", spot="Elsewhere", withMyPlace=True))
        self.assertEqual(scoped, dict(leaders=[], myPlace=None))
        profile = self.call("PUT", "/me", self.me, dict(name="Member", totals=self.totals, premium=True,
                                                        premiumUntil=4e9))["mine"]["profile"]
        self.assertFalse(profile["premium"])
        self.assertFalse(profile["publicProfile"])
        self.assertFalse(profile["statsPublic"])

    def test_podium_conditions_match_the_winning_ride_and_respect_privacy(self):
        self.publish(self.me, "rider")
        self.publish(self.audience, "viewer")
        record = dict(self.ride, id=str(UUID(int=0xABCD)).upper(), spot="Old Case", kite="K9", board="D1")
        later = dict(record, id=str(UUID(int=0xABCE)), startedAt=self.now-10, height=4, airtime=5, spot="Other")
        rides = [dict(later, windMS=12, windDirection=180), dict(record, spot="Cape Sunset", windMS=8, windDirection=315)]
        self.call("PUT", "/statistics", self.me, dict(generatedAt=self.now, update=dict(
            year=2026, rides=[self.ride], totals=self.totals, records=[record, later], publicRides=rides)))
        for score, spot, speed, direction in (("height", "Cape Sunset", 8, 315), ("airtime", "Other", 12, 180)):
            top = self.call("POST", "/tops", self.audience, {"metric":score})[0]
            self.assertEqual((top["spot"], top["windMS"], top["windDirection"]), (spot, speed, direction))
            self.assertEqual((top["kite"], top["board"]), ("K9", "D1"))
        self.call("PATCH", "/me", self.me, {"statsPublic":False})
        top = self.call("POST", "/tops", self.audience, {"metric":"height"})[0]
        self.assertTrue({"spot", "windMS", "windDirection"}.isdisjoint(top))
        self.call("PATCH", "/me", self.me, {"statsPublic":True})
        self.stats([], revision=1)
        self.call("PUT", "/me", self.me, dict(name="Rider", username="rider", totals=self.totals,
                                              records=[dict(record, id=str(UUID(int=0xABCF)))]))
        legacy = self.call("POST", "/tops", self.audience, {"metric":"height"})[0]
        self.assertEqual(legacy["spot"], "old case")
        self.assertIsNone(legacy["windMS"])

    def test_private_records_hide_values_and_exclude_all_leaderboards(self):
        rider = self.publish(self.me, "rider")["mine"]["id"]
        self.publish(self.audience, "viewer")
        ride = dict(self.ride, distance=12, heightSum=8)
        self.call("PUT", "/statistics", self.me, dict(generatedAt=self.now, update=dict(
            year=2026, rides=[self.ride], totals=self.totals, records=[ride], publicRides=[ride])))
        path = "/riders/" + rider
        self.assertEqual(self.call("GET", path, self.audience)["distance"], 12)
        self.assertIn(rider, [row["id"] for row in self.ranking(2026)])

        self.call("PATCH", "/me", self.me, {"recordsPublic": False})
        self.call("PATCH", "/me", self.me, {"recordsPublic": "false"}, expect=400)
        # Older clients still edit other profile fields without sending recordsPublic.
        self.call("PUT", "/me", self.me, dict(name="Rider", username="rider", totals=self.totals))
        hidden = self.call("GET", path, self.audience)
        self.assertFalse(hidden["rider"]["profile"]["recordsPublic"])
        self.assertNotIn("distance", hidden)
        self.assertEqual(hidden["rider"]["profile"]["totals"]["jumps"], 2)
        for row in (hidden["rider"]["profile"]["totals"], hidden["rides"][0], hidden["sessionRecords"][0]):
            self.assertTrue({"height", "airtime", "heightSum", "distance"}.isdisjoint(row))
        own = self.call("GET", path, self.me)
        self.assertEqual(own["distance"], 12)
        self.assertEqual(own["rides"][0]["height"], 5.2)
        queries = [dict(metric=metric) for metric in ("height", "airtime", "distance")]
        queries.append(dict(metric="rank", season=2026))
        for query in queries:
            for viewer in (self.me, self.audience):
                tops = self.call("POST", "/tops", viewer, dict(query, withMyPlace=True))
                self.assertNotIn(rider, [row["id"] for row in tops["leaders"]])
                if viewer == self.me:
                    self.assertIsNone(tops["myPlace"])

        self.call("PATCH", "/me", self.me, {"recordsPublic": True})
        self.assertEqual(self.call("GET", path, self.audience)["distance"], 12)
        for query in queries:
            self.assertIn(rider, [row["id"] for row in self.call("POST", "/tops", self.audience, query)])

    def test_message_attachment_private_and_retry_safe(self):
        sender = self.publish(self.me, "rider")["mine"]["id"]
        peer = self.publish(self.audience, "viewer")["mine"]["id"]
        message = str(UUID(int=105))
        outgoing = "/messages/" + peer + "/" + message
        incoming = "/messages/" + sender + "/" + message
        file = {"filename": "Каталка.txt", "contentType": "text/plain", "data": "cmlkZXI="}
        payload = {"text": "", "attachment": file}
        result = self.call("PUT", outgoing, self.me, payload)
        self.assertEqual(result[0]["attachment"], {"filename": "Каталка.txt", "contentType": "text/plain", "size": 5})
        self.assertEqual(self.call("PUT", outgoing, self.me, payload), result)
        self.call("PUT", outgoing, self.me, {"text": "", "attachment": dict(file, data="ZmFrZQ==")}, expect=409)
        self.assertEqual(self.call("GET", incoming + "/attachment", self.audience, raw=True), b"rider")
        self.assertEqual(self.call("GET", outgoing + "/attachment", self.me, raw=True), b"rider")
        self.call("GET", incoming + "/attachment", "f" * 72, expect=404)
        self.call("GET", incoming + "/attachment", self.me, expect=404)
        self.call("PUT", outgoing, self.me, {"text": "", "attachment": dict(file, filename="../secret.txt")}, expect=400)
        binary = b"\xff" * service.MAX_ATTACHMENT_BYTES
        large_file = dict(file, data=base64.b64encode(binary).decode("ascii"))
        second = "/messages/" + peer + "/" + str(UUID(int=106))
        received = self.call("PUT", second, self.me, {"text": "", "attachment": large_file})
        self.assertEqual(received[-1]["attachment"]["size"], len(binary))


if __name__ == "__main__":
    unittest.main()
