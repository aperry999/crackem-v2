\set ON_ERROR_STOP 0
begin;
insert into auth.users(id, email) values ('00000000-0000-0000-0000-0000000000a1','a@x'),('00000000-0000-0000-0000-0000000000b2','b@x') on conflict do nothing;
set local test.uid = '00000000-0000-0000-0000-0000000000a1';
select nickname_problem('ab') p1, nickname_problem('Grape Ape') p2, nickname_problem('Spicy Hops') p3, nickname_problem('sh1t') p4, nickname_problem('ShitFace') p5, nickname_problem('big dick') p6, nickname_problem('_x') p7;
select set_board_name('name', null, 'Ana Rivera');
select set_board_name('nickname', 'Hop Head', null);
select trivia_label('00000000-0000-0000-0000-0000000000a1');
set local test.uid = '00000000-0000-0000-0000-0000000000b2';
select nickname_available('hop head ') avail_taken, nickname_available('Hoppy') avail_free;
savepoint s; select set_board_name('nickname', ' HOP HEAD', null); rollback to s;
savepoint s2; select set_board_name('nickname', null, null); rollback to s2;
select set_board_name('hidden', 'Hoppy', null);
select trivia_label('00000000-0000-0000-0000-0000000000b2') hidden_label, (select nickname from profiles where id='00000000-0000-0000-0000-0000000000b2');
select set_board_name('nickname', null, null);
set local test.uid = '00000000-0000-0000-0000-0000000000a1';
select set_board_name('name', null, null);
select my_board_name();
rollback;
