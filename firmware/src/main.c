/*
 * Smart Tracker Tag — เฟิร์มแวร์ต้นแบบ v2 (nRF Connect SDK / Zephyr)
 *
 * ระดับสิทธิ์
 *   Owner (1 คน)  : คนแรกที่สแกน QR บนสติ๊กเกอร์ ทำได้ทุกอย่าง แต่งตั้ง/ถอด/โอนสิทธิ์
 *   Operator      : Owner แต่งตั้ง เปลี่ยนกุญแจติดตาม ส่งเสียง ตั้งค่า
 *   Member        : ถือ "กุญแจติดตาม" อย่างเดียว ดูตำแหน่งได้ สั่งงานไม่ได้
 *
 * กุญแจ
 *   TRK_MASTER_KEY : seed ที่พิมพ์เป็น QR บนสติ๊กเกอร์ (ใช้อ้างสิทธิ์ครั้งแรก)
 *   cfg.track_key  : กุญแจติดตาม (Member ใช้) ตอนยังไม่มีเจ้าของ = seed บนสติ๊กเกอร์
 *   cfg.slot[i].key: กุญแจส่วนตัวของ Owner/Operator แต่ละคน (สูงสุด 4 คน)
 *
 * สัญญาณที่ส่ง
 *   Advertising  : Manufacturer data [A7][ver][rolling id 16]   ← จาก track_key (ทุกคนที่มีสิทธิ์เห็น)
 *   Scan response: Service data FFF0 [A9][tag 6B x 4 ช่อง]      ← จากกุญแจแต่ละ admin
 *   ทำให้ Owner/Operator หาสติ๊กเกอร์เจอเสมอ แม้มีคนเปลี่ยน track_key แล้ว
 *
 * โปรโตคอลต้องตรงกับแอป (app/lib/main.dart) และ tools/provision.py
 */
#include <zephyr/kernel.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/bluetooth/crypto.h>
#include <zephyr/settings/settings.h>
#include <zephyr/sys/byteorder.h>
#if defined(CONFIG_MCUMGR_MGMT_NOTIFICATION_HOOKS)
#include <zephyr/mgmt/mcumgr/mgmt/callbacks.h>
#include <zephyr/mgmt/mcumgr/mgmt/mgmt_defines.h>
#define TRK_OTA 1
#endif
#include <string.h>

#include "key.h" /* TRK_MASTER_KEY[16] — สร้างด้วย tools/provision.py */

/* ---------- ค่าคงที่ของโปรโตคอล ---------- */
#define COMPANY_ID         0xFFFF   /* ทดสอบเท่านั้น */
#define SVC_UUID16         0xFFF0   /* ทดสอบเท่านั้น */
#define MAGIC_ADV          0xA7
#define MAGIC_CALL         0xA8
#define MAGIC_ADMIN        0xA9
#define PROTO_VERSION      0x02
#define ROT_PERIOD_S       86400
#define UNSYNCED_EPOCH     0xFFFFFFFFu
#define MAX_ADMINS         4
#define ADMIN_TAG_LEN      6
#define NO_SLOT            0xFF     /* ใช้ตอนอ้างสิทธิ์ด้วย QR บนสติ๊กเกอร์ */

#define ADV_SLOW           3200     /* 2 วินาที */
#define ADV_FAST           160      /* 100 ms */
#define LISTEN_EVERY_S     30
#define LISTEN_WINDOW      176
#define LISTEN_MS          110
#define AWAKE_S            120
#define DFU_WINDOW_S       600

enum { MODE_NORMAL = 0, MODE_STEALTH = 1 };
enum { ROLE_NONE = 0, ROLE_OWNER = 1, ROLE_OPERATOR = 2 };
enum {
	CMD_FIND = 1, CMD_SET_TIME, CMD_SET_MODE, CMD_ROTATE, CMD_SET_FIXED, CMD_DFU_ENABLE,
	CMD_CLAIM, CMD_ADD_OPERATOR, CMD_REMOVE_ADMIN, CMD_TRANSFER_OWNER, CMD_LEAVE,
	CMD_REKEY, CMD_WHOAMI, CMD_GET_TRACKKEY,
};

#define TRK_UUID(n) BT_UUID_128_ENCODE(n, 0x5a17, 0x4e2b, 0x9c3d, 0x1f2e3d4c5b6a)
static struct bt_uuid_128 svc_uuid   = BT_UUID_INIT_128(TRK_UUID(0x7a1e0001));
static struct bt_uuid_128 nonce_uuid = BT_UUID_INIT_128(TRK_UUID(0x7a1e0002));
static struct bt_uuid_128 cmd_uuid   = BT_UUID_INIT_128(TRK_UUID(0x7a1e0003));
static struct bt_uuid_128 resp_uuid  = BT_UUID_INIT_128(TRK_UUID(0x7a1e0004));

/* ---------- สถานะ ---------- */
struct admin_slot {
	uint8_t role;
	uint8_t order;   /* ลำดับการแต่งตั้ง ใช้เลือกคนรับช่วง Owner */
	uint8_t key[16];
};

static struct {
	uint32_t rot_offset;
	uint32_t fixed_epoch;
	uint8_t mode;
	uint8_t fixed;
	uint8_t next_order;
	uint8_t reserved;
	uint8_t track_key[16];
	struct admin_slot slot[MAX_ADMINS];
} cfg;
static bool cfg_loaded;

static uint8_t k_id[16], k_call[16];
static uint8_t nonce[16];
static uint8_t resp[16];
static uint8_t pending_cmd[16], pending_payload[16], pending_slot;
static uint8_t call_buf[19];

static bool time_synced;
static uint32_t time_base;
static int64_t uptime_at_sync_s;
static bool awake;
static bool connected;
static int64_t dfu_open_until;

static struct bt_le_ext_adv *adv_1m, *adv_coded;
/* ไฟ: บอร์ดที่กำหนด trk-led ในไฟล์ overlay ของบอร์ด ใช้ขานั้น (เช่น micro:bit) ไม่งั้นใช้ led0 */
#if DT_NODE_EXISTS(DT_ALIAS(trk_led))
#define TRK_LED_NODE DT_ALIAS(trk_led)
#else
#define TRK_LED_NODE DT_ALIAS(led0)
#endif
static const struct gpio_dt_spec led = GPIO_DT_SPEC_GET(TRK_LED_NODE, gpios);
#if DT_NODE_EXISTS(DT_ALIAS(trk_ledcol))
/* LED แบบเมทริกซ์: ต้องดึงขาคอลัมน์ลงด้วย ไฟถึงจะติด */
static const struct gpio_dt_spec ledcol = GPIO_DT_SPEC_GET(DT_ALIAS(trk_ledcol), gpios);
#endif
#if DT_NODE_EXISTS(DT_ALIAS(trk_buzzer))
/* ลำโพง/บัซเซอร์แบบ passive: สลับขาประมาณ 2.7 kHz ให้มีเสียง */
#define TRK_HAS_TONE 1
static const struct gpio_dt_spec buzzer = GPIO_DT_SPEC_GET(DT_ALIAS(trk_buzzer), gpios);
static void tone_fn(struct k_timer *t)
{
	gpio_pin_toggle_dt(&buzzer);
}
K_TIMER_DEFINE(tone_timer, tone_fn, NULL);
#endif

static uint8_t mfg[2 + 1 + 1 + 16];
static uint8_t svc[2 + 1 + MAX_ADMINS * ADMIN_TAG_LEN];
static const struct bt_data ad[] = {
	BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
	BT_DATA(BT_DATA_MANUFACTURER_DATA, mfg, sizeof(mfg)),
};
static const struct bt_data sd[] = {
	BT_DATA(BT_DATA_SVC_DATA16, svc, sizeof(svc)),
};

/* ---------- คริปโต ---------- */
static void derive(const uint8_t key[16], uint8_t label, uint8_t out[16])
{
	uint8_t in[16] = { label };
	bt_encrypt_be(key, in, out);
}

static void load_track_keys(void)
{
	derive(cfg.track_key, 0x01, k_id);
	derive(cfg.track_key, 0x03, k_call);
}

/* ---------- ค่าตั้ง + แฟลช ---------- */
static void factory_reset(void)
{
	memset(&cfg, 0, sizeof(cfg));
	cfg.fixed_epoch = UNSYNCED_EPOCH;
	cfg.next_order = 1;
	memcpy(cfg.track_key, TRK_MASTER_KEY, 16); /* กลับไปใช้ QR บนสติ๊กเกอร์ */
	load_track_keys();
}

static bool claimed(void)
{
	for (int i = 0; i < MAX_ADMINS; i++) {
		if (cfg.slot[i].role != ROLE_NONE) {
			return true;
		}
	}
	return false;
}

static int trk_set(const char *name, size_t len, settings_read_cb read_cb, void *cb_arg)
{
	const char *next;
	if (settings_name_steq(name, "cfg2", &next) && !next && len == sizeof(cfg)) {
		if (read_cb(cb_arg, &cfg, sizeof(cfg)) == sizeof(cfg)) {
			cfg_loaded = true;
		}
	}
	return 0;
}
SETTINGS_STATIC_HANDLER_DEFINE(trk, "trk", NULL, trk_set, NULL, NULL);

static void save_cfg(void)
{
	settings_save_one("trk/cfg2", &cfg, sizeof(cfg));
}

/* ---------- เวลา + รหัสหมุนเวียน ---------- */
static uint32_t now_unix(void)
{
	return time_base + (uint32_t)(k_uptime_get() / 1000 - uptime_at_sync_s);
}

static uint32_t raw_epoch(void)
{
	return time_synced ? now_unix() / ROT_PERIOD_S : UNSYNCED_EPOCH;
}

static uint32_t current_epoch(void)
{
	return cfg.fixed ? cfg.fixed_epoch : raw_epoch();
}

static void refresh_adv_data(void)
{
	uint8_t in[16] = { 0 }, k[16], tmp[16];

	sys_put_be32(current_epoch(), in);
	sys_put_be32(cfg.rot_offset, in + 4);

	/* รหัสสำหรับทุกคนที่มีกุญแจติดตาม */
	sys_put_le16(COMPANY_ID, mfg);
	mfg[2] = MAGIC_ADV;
	mfg[3] = PROTO_VERSION;
	bt_encrypt_be(k_id, in, &mfg[4]);

	/* ป้ายสำหรับ Owner/Operator ช่องว่างใส่ค่าสุ่ม คนนอกจึงไม่รู้ว่ามีกี่คน */
	sys_put_le16(SVC_UUID16, svc);
	svc[2] = MAGIC_ADMIN;
	for (int i = 0; i < MAX_ADMINS; i++) {
		uint8_t *dst = &svc[3 + i * ADMIN_TAG_LEN];
		if (cfg.slot[i].role != ROLE_NONE) {
			derive(cfg.slot[i].key, 0x01, k);
			bt_encrypt_be(k, in, tmp);
			memcpy(dst, tmp, ADMIN_TAG_LEN);
		} else {
			bt_rand(dst, ADMIN_TAG_LEN);
		}
	}

	if (adv_1m) {
		bt_le_ext_adv_set_data(adv_1m, ad, ARRAY_SIZE(ad), sd, ARRAY_SIZE(sd));
	}
	if (adv_coded) {
		bt_le_ext_adv_set_data(adv_coded, ad, ARRAY_SIZE(ad), NULL, 0);
	}
}

/* ---------- การส่งสัญญาณ ---------- */
static void adv_stop(void)
{
	if (adv_1m) {
		bt_le_ext_adv_stop(adv_1m);
	}
	if (adv_coded) {
		bt_le_ext_adv_stop(adv_coded);
	}
}

static void adv_start(bool fast)
{
	uint16_t iv = fast ? ADV_FAST : ADV_SLOW;
	struct bt_le_adv_param p1 = BT_LE_ADV_PARAM_INIT(BT_LE_ADV_OPT_CONNECTABLE, iv, iv + 16, NULL);
	struct bt_le_adv_param p2 = BT_LE_ADV_PARAM_INIT(BT_LE_ADV_OPT_EXT_ADV | BT_LE_ADV_OPT_CODED,
							 iv, iv + 16, NULL);

	if (!adv_1m) {
		bt_le_ext_adv_create(&p1, NULL, &adv_1m);
		bt_le_ext_adv_create(&p2, NULL, &adv_coded);
	} else {
		adv_stop();
		bt_le_ext_adv_update_param(adv_1m, &p1);
		bt_le_ext_adv_update_param(adv_coded, &p2);
	}
	refresh_adv_data();
	if (!connected) {
		bt_le_ext_adv_start(adv_1m, BT_LE_EXT_ADV_START_DEFAULT);
	}
	bt_le_ext_adv_start(adv_coded, BT_LE_EXT_ADV_START_DEFAULT);
}

/* ---------- โหมดล่องหน ---------- */
static void listen_start_fn(struct k_work *w);
static void listen_stop_fn(struct k_work *w);
static void sleep_fn(struct k_work *w);
static void call_fn(struct k_work *w);
static K_WORK_DELAYABLE_DEFINE(listen_start, listen_start_fn);
static K_WORK_DELAYABLE_DEFINE(listen_stop, listen_stop_fn);
static K_WORK_DELAYABLE_DEFINE(sleep_work, sleep_fn);
static K_WORK_DEFINE(call_work, call_fn);

static bool find_call(struct bt_data *data, void *user)
{
	if (data->type == BT_DATA_MANUFACTURER_DATA && data->data_len >= sizeof(call_buf) &&
	    sys_get_le16(data->data) == COMPANY_ID && data->data[2] == MAGIC_CALL) {
		memcpy(call_buf, data->data, sizeof(call_buf));
		k_work_submit(&call_work);
		return false;
	}
	return true;
}

static void scan_cb(const bt_addr_le_t *addr, int8_t rssi, uint8_t type, struct net_buf_simple *buf)
{
	bt_data_parse(buf, find_call, NULL);
}

/* Member ก็เรียกได้ เพราะ k_call มาจากกุญแจติดตาม */
static void call_fn(struct k_work *w)
{
	uint8_t in[16] = { 0 }, out[16];
	bool hit = false;

	if (time_synced) {
		uint32_t minute = now_unix() / 60;
		for (int d = -1; d <= 1 && !hit; d++) {
			sys_put_be32(minute + d, in);
			bt_encrypt_be(k_call, in, out);
			hit = !memcmp(out, &call_buf[3], 8);
		}
	} else {
		sys_put_be32(UNSYNCED_EPOCH, in);
		bt_encrypt_be(k_call, in, out);
		hit = !memcmp(out, &call_buf[11], 8);
	}
	if (hit && !awake) {
		awake = true;
		bt_le_scan_stop();
		adv_start(true);
		k_work_schedule(&sleep_work, K_SECONDS(AWAKE_S));
	}
}

static void sleep_fn(struct k_work *w)
{
	if (cfg.mode == MODE_STEALTH && !connected) {
		awake = false;
		adv_stop();
	}
}

static void listen_start_fn(struct k_work *w)
{
	if (cfg.mode == MODE_STEALTH && !awake && !connected) {
		struct bt_le_scan_param sp = {
			.type = BT_LE_SCAN_TYPE_PASSIVE,
			.options = BT_LE_SCAN_OPT_NONE,
			.interval = LISTEN_WINDOW,
			.window = LISTEN_WINDOW,
		};
		if (bt_le_scan_start(&sp, scan_cb) == 0) {
			k_work_schedule(&listen_stop, K_MSEC(LISTEN_MS));
		}
	}
	if (cfg.mode == MODE_STEALTH) {
		k_work_schedule(&listen_start, K_SECONDS(LISTEN_EVERY_S));
	}
}

static void listen_stop_fn(struct k_work *w)
{
	bt_le_scan_stop();
}

static void apply_mode(void)
{
	if (cfg.mode == MODE_NORMAL) {
		awake = false;
		k_work_cancel_delayable(&listen_start);
		adv_start(false);
	} else if (!connected) {
		if (awake) {
			adv_start(true);
		} else {
			adv_stop();
		}
		k_work_schedule(&listen_start, K_SECONDS(1));
	}
}

/* ---------- LED / buzzer ---------- */
static int blink_left;
static void blink_fn(struct k_work *w);
static K_WORK_DELAYABLE_DEFINE(blink_work, blink_fn);

static void blink_fn(struct k_work *w)
{
	gpio_pin_toggle_dt(&led);
#ifdef TRK_HAS_TONE
	if (blink_left & 1) {
		k_timer_start(&tone_timer, K_USEC(185), K_USEC(185));
	} else {
		k_timer_stop(&tone_timer);
		gpio_pin_set_dt(&buzzer, 0);
	}
#endif
	if (--blink_left > 0) {
		k_work_schedule(&blink_work, K_MSEC(250));
	} else {
		gpio_pin_set_dt(&led, 0);
#ifdef TRK_HAS_TONE
		k_timer_stop(&tone_timer);
		gpio_pin_set_dt(&buzzer, 0);
#endif
	}
}

/* ---------- อัปเดตเฟิร์มแวร์: รับไฟล์เฉพาะหลัง admin สั่ง (เฉพาะ build แบบ OTA) ---------- */
#ifdef TRK_OTA
static enum mgmt_cb_return dfu_gate(uint32_t event, enum mgmt_cb_return prev_status, int32_t *rc,
				    uint16_t *group, bool *abort_more, void *data, size_t data_size)
{
	if (k_uptime_get() > dfu_open_until) {
		*rc = MGMT_ERR_EACCESSDENIED;
		return MGMT_CB_ERROR_RC;
	}
	return MGMT_CB_OK;
}

static struct mgmt_callback dfu_gate_cb = {
	.callback = dfu_gate,
	.event_id = MGMT_EVT_OP_IMG_MGMT_DFU_CHUNK,
};
#endif

/* ---------- ถอนสิทธิ์ตัวเอง ---------- */
static void leave(uint8_t s)
{
	bool was_owner = cfg.slot[s].role == ROLE_OWNER;

	memset(&cfg.slot[s], 0, sizeof(cfg.slot[s]));
	if (was_owner) {
		int best = -1;
		for (int i = 0; i < MAX_ADMINS; i++) {
			if (cfg.slot[i].role == ROLE_OPERATOR &&
			    (best < 0 || cfg.slot[i].order < cfg.slot[best].order)) {
				best = i;
			}
		}
		if (best >= 0) {
			cfg.slot[best].role = ROLE_OWNER; /* Operator ที่แต่งตั้งก่อนสุดรับช่วง */
		} else {
			factory_reset();                  /* ไม่เหลือใคร: กลับไปใช้ QR เดิม */
			apply_mode();
		}
	}
	save_cfg();
	refresh_adv_data();
}

/* ---------- ทำตามคำสั่ง (ผ่านการตรวจสิทธิ์แล้ว) ---------- */
static void cmd_fn(struct k_work *w)
{
	const uint8_t *c = pending_cmd;
	const uint8_t *p = pending_payload;
	uint8_t s = c[2];

	switch (c[0]) {
	case CMD_FIND:
		blink_left = 40;
		k_work_schedule(&blink_work, K_NO_WAIT);
		break;
	case CMD_SET_TIME:
		time_base = sys_get_be32(c + 2);
		uptime_at_sync_s = k_uptime_get() / 1000;
		time_synced = true;
		refresh_adv_data();
		break;
	case CMD_SET_MODE:
		cfg.mode = c[2] ? MODE_STEALTH : MODE_NORMAL;
		save_cfg();
		apply_mode();
		break;
	case CMD_ROTATE:
		cfg.rot_offset++;
		save_cfg();
		refresh_adv_data();
		break;
	case CMD_SET_FIXED:
		cfg.fixed_epoch = raw_epoch();
		cfg.fixed = c[2] ? 1 : 0;
		save_cfg();
		refresh_adv_data();
		break;
	case CMD_DFU_ENABLE:
		dfu_open_until = k_uptime_get() + DFU_WINDOW_S * 1000LL;
		break;
	case CMD_CLAIM:
		if (!claimed()) {
			cfg.slot[0].role = ROLE_OWNER;
			cfg.slot[0].order = cfg.next_order++;
			memcpy(cfg.slot[0].key, p, 16);
			save_cfg();
			refresh_adv_data();
		}
		break;
	case CMD_ADD_OPERATOR:
		if (s < MAX_ADMINS && cfg.slot[s].role == ROLE_NONE) {
			cfg.slot[s].role = ROLE_OPERATOR;
			cfg.slot[s].order = cfg.next_order++;
			memcpy(cfg.slot[s].key, p, 16);
			save_cfg();
			refresh_adv_data();
		}
		break;
	case CMD_REMOVE_ADMIN:
		if (s < MAX_ADMINS && s != pending_slot) {
			memset(&cfg.slot[s], 0, sizeof(cfg.slot[s]));
			save_cfg();
			refresh_adv_data();
		}
		break;
	case CMD_TRANSFER_OWNER:
		if (s < MAX_ADMINS && cfg.slot[s].role == ROLE_OPERATOR) {
			cfg.slot[s].role = ROLE_OWNER;
			cfg.slot[pending_slot].role = ROLE_OPERATOR;
			save_cfg();
		}
		break;
	case CMD_LEAVE:
		leave(pending_slot);
		break;
	case CMD_REKEY:
		memcpy(cfg.track_key, p, 16);
		cfg.rot_offset = 0;
		load_track_keys();
		save_cfg();
		refresh_adv_data();
		break;
	default:
		break;
	}
}
static K_WORK_DEFINE(cmd_work, cmd_fn);

/* ---------- GATT ---------- */
static ssize_t read_nonce(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			  uint16_t len, uint16_t offset)
{
	return bt_gatt_attr_read(conn, attr, buf, len, offset, nonce, sizeof(nonce));
}

static ssize_t read_resp(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			 uint16_t len, uint16_t offset)
{
	return bt_gatt_attr_read(conn, attr, buf, len, offset, resp, sizeof(resp));
}

/*
 * แอปเขียน 48 ไบต์: M(16) | P_enc(16) | MAC(16)
 *   M      = [cmd][slot][args 14]          slot = ช่องของผู้สั่ง หรือ 0xFF ตอนอ้างสิทธิ์
 *   P_enc  = payload XOR AES(k_enc, nonce)  ใช้ส่งกุญแจแบบเข้ารหัส
 *   MAC    = AES(k_mac, AES(k_mac, nonce XOR M) XOR P_enc)
 *   k_mac/k_enc มาจากกุญแจของผู้สั่ง (label 0x02/0x05) หรือจาก seed บนสติ๊กเกอร์ตอนอ้างสิทธิ์ (0x04/0x06)
 */
static ssize_t write_cmd(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *buf,
			 uint16_t len, uint16_t offset, uint8_t flags)
{
	const uint8_t *m = buf, *penc = m + 16, *mac = m + 32;
	uint8_t cmd = m[0], slot = m[1];
	uint8_t used[16], kmac[16], kenc[16], x[16], t[16], diff = 0, role;

	if (offset != 0 || len != 48) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
	}
	memcpy(used, nonce, 16);
	bt_rand(nonce, sizeof(nonce)); /* nonce ใช้ได้ครั้งเดียว */

	if (slot == NO_SLOT) {
		if (cmd != CMD_CLAIM || claimed()) {
			return BT_GATT_ERR(BT_ATT_ERR_AUTHORIZATION); /* มีเจ้าของแล้ว */
		}
		derive(TRK_MASTER_KEY, 0x04, kmac);
		derive(TRK_MASTER_KEY, 0x06, kenc);
		role = ROLE_NONE;
	} else {
		if (slot >= MAX_ADMINS || cfg.slot[slot].role == ROLE_NONE) {
			return BT_GATT_ERR(BT_ATT_ERR_AUTHORIZATION);
		}
		derive(cfg.slot[slot].key, 0x02, kmac);
		derive(cfg.slot[slot].key, 0x05, kenc);
		role = cfg.slot[slot].role;
	}

	for (int i = 0; i < 16; i++) {
		x[i] = used[i] ^ m[i];
	}
	bt_encrypt_be(kmac, x, t);
	for (int i = 0; i < 16; i++) {
		x[i] = t[i] ^ penc[i];
	}
	bt_encrypt_be(kmac, x, t);
	for (int i = 0; i < 16; i++) {
		diff |= t[i] ^ mac[i];
	}
	if (diff) {
		return BT_GATT_ERR(BT_ATT_ERR_AUTHORIZATION);
	}

	/* ตรวจสิทธิ์ตามระดับ */
	if (cmd == CMD_CLAIM && role != ROLE_NONE) {
		return BT_GATT_ERR(BT_ATT_ERR_AUTHORIZATION);
	}
	if ((cmd == CMD_ADD_OPERATOR || cmd == CMD_REMOVE_ADMIN || cmd == CMD_TRANSFER_OWNER) &&
	    role != ROLE_OWNER) {
		return BT_GATT_ERR(BT_ATT_ERR_AUTHORIZATION);
	}

	/* คำสั่งที่ตอบกลับ: ผลลัพธ์เข้ารหัสด้วย AES(k_enc, nonce ที่แก้ไบต์แรก) */
	if (cmd == CMD_WHOAMI || cmd == CMD_GET_TRACKKEY) {
		uint8_t plain[16] = { 0 };
		if (cmd == CMD_WHOAMI) {
			plain[0] = role;
			plain[1] = slot;
			for (int i = 0; i < MAX_ADMINS; i++) {
				plain[2 + i] = cfg.slot[i].role;
			}
		} else {
			memcpy(plain, cfg.track_key, 16);
		}
		used[0] ^= 0x80;
		bt_encrypt_be(kenc, used, t);
		for (int i = 0; i < 16; i++) {
			resp[i] = plain[i] ^ t[i];
		}
		return len;
	}

	bt_encrypt_be(kenc, used, t);
	for (int i = 0; i < 16; i++) {
		pending_payload[i] = penc[i] ^ t[i];
	}
	memcpy(pending_cmd, m, 16);
	pending_slot = slot;
	k_work_submit(&cmd_work);
	return len;
}

BT_GATT_SERVICE_DEFINE(trk_svc,
	BT_GATT_PRIMARY_SERVICE(&svc_uuid),
	BT_GATT_CHARACTERISTIC(&nonce_uuid.uuid, BT_GATT_CHRC_READ, BT_GATT_PERM_READ,
			       read_nonce, NULL, NULL),
	BT_GATT_CHARACTERISTIC(&cmd_uuid.uuid, BT_GATT_CHRC_WRITE, BT_GATT_PERM_WRITE,
			       NULL, write_cmd, NULL),
	BT_GATT_CHARACTERISTIC(&resp_uuid.uuid, BT_GATT_CHRC_READ, BT_GATT_PERM_READ,
			       read_resp, NULL, NULL),
);

/* ---------- การเชื่อมต่อ ---------- */
static void after_disconnect_fn(struct k_work *w)
{
	apply_mode();
}
static K_WORK_DEFINE(after_disconnect, after_disconnect_fn);

static void on_connected(struct bt_conn *conn, uint8_t err)
{
	if (!err) {
		connected = true;
		bt_rand(nonce, sizeof(nonce));
		memset(resp, 0, sizeof(resp));
	}
}

static void on_disconnected(struct bt_conn *conn, uint8_t reason)
{
	connected = false;
	k_work_submit(&after_disconnect);
}

BT_CONN_CB_DEFINE(conn_cbs) = {
	.connected = on_connected,
	.disconnected = on_disconnected,
};

static void rotate_fn(struct k_work *w);
static K_WORK_DELAYABLE_DEFINE(rotate_work, rotate_fn);
static void rotate_fn(struct k_work *w)
{
	refresh_adv_data();
	k_work_schedule(&rotate_work, K_SECONDS(60));
}

int main(void)
{
	gpio_pin_configure_dt(&led, GPIO_OUTPUT_INACTIVE);
#if DT_NODE_EXISTS(DT_ALIAS(trk_ledcol))
	gpio_pin_configure_dt(&ledcol, GPIO_OUTPUT_ACTIVE);
#endif
#ifdef TRK_HAS_TONE
	gpio_pin_configure_dt(&buzzer, GPIO_OUTPUT_INACTIVE);
#endif
#ifdef TRK_OTA
	mgmt_callback_register(&dfu_gate_cb);
#endif

	if (bt_enable(NULL)) {
		return 0;
	}
	settings_subsys_init();
	settings_load();
	if (!cfg_loaded) {
		factory_reset();
	}
	load_track_keys();
	bt_rand(nonce, sizeof(nonce));

	apply_mode();
	k_work_schedule(&rotate_work, K_SECONDS(60));
	return 0;
}
