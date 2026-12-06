alter table budget_v2.orders
 drop constraint orders_project_manager_assignment_fkey,
 add constraint orders_project_manager_member_fkey
 foreign key (project_manager_id) references budget_v2.members(user_id) on delete restrict;
