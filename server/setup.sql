-- Smart Tracker: เซิร์ฟเวอร์เครือข่ายช่วยหา (Supabase / PostgreSQL)
-- วิธีใช้: Supabase → SQL Editor → New query → วางทั้งไฟล์ → Run (รันซ้ำได้ ไม่พัง)
--
-- หลักความเป็นส่วนตัว
--   - มือถือที่ได้ยินสติ๊กเกอร์ส่งแค่ "ลายนิ้วมือ" (SHA-256) ของรหัสหมุนเวียน + พิกัด + เวลา
--     รหัสหมุนเวียนเปลี่ยนทุกวัน และไม่บอกว่าเป็นของใคร
--   - ใครก็ "เพิ่ม" รายงานได้ แต่ "อ่านทั้งตาราง" ไม่ได้
--   - เจ้าของเท่านั้นที่คำนวณรหัสของสติ๊กเกอร์ตัวเองได้ (มีกุญแจ) จึงถามหาได้เฉพาะของตัวเอง
--   - รายงานเก่ากว่า 7 วันถูกลบอัตโนมัติ
--   - รันซ้ำได้: อัปเดตฐานข้อมูลเดิมโดยไม่ลบรายงานที่มีอยู่

create table if not exists public.reports (
  id          bigint generated always as identity primary key,
  rid_hash    text        not null check (rid_hash ~ '^[0-9a-f]{64}$'),
  lat         double precision not null check (lat between -90 and 90),
  lon         double precision not null check (lon between -180 and 180),
  acc         real        not null default 0 check (acc between 0 and 5000),
  rssi        smallint    not null check (rssi between -127 and 20),
  source      text        not null default 'app' check (source in ('app', 'gateway')),
  created_at  timestamptz not null default now()
);

-- ความดันอากาศ (hPa) จากบารอมิเตอร์ของมือถือที่ช่วยหา ใช้บอกว่าของอยู่ชั้นไหน (มีหรือไม่มีก็ได้)
alter table public.reports add column if not exists hpa real
  check (hpa is null or hpa between 300 and 1100);

create index if not exists reports_rid_hash_time on public.reports (rid_hash, created_at desc);
create index if not exists reports_time on public.reports (created_at);

alter table public.reports enable row level security;

-- ใครก็เพิ่มรายงานได้ (ผู้ช่วยหาไม่ต้องสมัครสมาชิก)
drop policy if exists "anyone can report" on public.reports;
create policy "anyone can report" on public.reports
  for insert to anon, authenticated
  with check (true);

-- ไม่มีนโยบาย select = อ่านตารางตรง ๆ ไม่ได้เลย
revoke all on public.reports from anon, authenticated;
grant insert (rid_hash, lat, lon, acc, rssi, source, hpa) on public.reports to anon, authenticated;

-- เจ้าของถามหาเฉพาะลายนิ้วมือที่ตัวเองคำนวณได้ (ไม่เกิน 50 ค่า ย้อนหลังไม่เกิน 7 วัน)
drop function if exists public.find_reports(text[], int); -- ผลลัพธ์มีคอลัมน์เพิ่ม ต้องลบของเดิมก่อน
create function public.find_reports(hashes text[], since_hours int default 72)
returns table (rid_hash text, lat double precision, lon double precision, acc real,
               rssi smallint, source text, hpa real, created_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select r.rid_hash, r.lat, r.lon, r.acc, r.rssi, r.source, r.hpa, r.created_at
  from public.reports r
  where r.rid_hash = any (hashes[1:50])
    and r.created_at > now() - make_interval(hours => least(greatest(since_hours, 1), 168))
  order by r.created_at desc
  limit 300;
$$;

revoke all on function public.find_reports(text[], int) from public;
grant execute on function public.find_reports(text[], int) to anon, authenticated;

-- ลบรายงานเก่ากว่า 7 วันเอง ทุกครั้งที่มีรายงานใหม่เข้ามา (ไม่ต้องตั้งเวลา)
create or replace function public.purge_old_reports()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.reports where created_at < now() - interval '7 days';
  return null;
end;
$$;

drop trigger if exists reports_purge on public.reports;
create trigger reports_purge
  after insert on public.reports
  for each statement execute function public.purge_old_reports();
