class AddIndexesToSubmissions < ActiveRecord::Migration[6.1]
  disable_ddl_transaction!

  def change
    add_index :submissions, :created_at,                       algorithm: :concurrently, if_not_exists: true
    add_index :submissions, :finished_at,                      algorithm: :concurrently, if_not_exists: true
    add_index :submissions, [:status_id, :finished_at],        algorithm: :concurrently, if_not_exists: true, name: "index_submissions_on_status_id_and_finished_at"
  end
end
