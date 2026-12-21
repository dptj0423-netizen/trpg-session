-- 방 나가기: 참가자 목록에서 나를 빼고, 남은 사람이 없으면 그 방의 모든 데이터를 지워요.
-- trpg.sql 을 이미 실행한 프로젝트에서 한 번만 실행하면 돼요. 다시 실행해도 괜찮아요.
-- 돌려주는 값 = 나간 뒤 남은 사람 수 (0이면 방이 지워진 것)
create or replace function trpg.leave_room(p_code text, p_member uuid) returns integer
language plpgsql volatile security definer set search_path = '' as $$
declare n integer;
begin
  delete from trpg.members where id = p_member and room_code = upper(p_code);
  select count(*) into n from trpg.members where room_code = upper(p_code);
  if n = 0 then
    delete from trpg.messages where room_code = upper(p_code);
    delete from trpg.avatars  where room_code = upper(p_code);
    delete from trpg.rooms    where code = upper(p_code);
  end if;
  return n;
end $$;

revoke all on function trpg.leave_room(text, uuid) from public;
grant execute on function trpg.leave_room(text, uuid) to anon, authenticated;
