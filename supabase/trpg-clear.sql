-- 새 시나리오를 불러올 때 키퍼가 방의 채팅 기록을 지우는 기능
-- trpg.sql 을 이미 실행한 프로젝트에서 한 번만 실행하면 돼요. 다시 실행해도 괜찮아요.
-- 키퍼 키가 맞을 때만 지워져요. 방, 참가자, 프사는 그대로 남아요.
create or replace function trpg.clear_messages(p_code text, p_keeper text) returns integer
language plpgsql volatile security definer set search_path = '' as $$
declare n integer;
begin
  if not trpg._is_keeper(upper(p_code), p_keeper) then raise exception 'keeper only'; end if;
  delete from trpg.messages where room_code = upper(p_code);
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function trpg.clear_messages(text, text) from public;
grant execute on function trpg.clear_messages(text, text) to anon, authenticated;
