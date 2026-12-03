package com.example.regform

import android.content.Context
import androidx.room.*
import kotlinx.coroutines.flow.Flow

// 1. ENTITY (The Table Structure)
@Entity(tableName = "students")
data class StudentEntity(
    @PrimaryKey(autoGenerate = true) val id: Int = 0,
    val name: String,
    val regNumber: String,
    val email: String,
    val gender: String,
    val studyProgramme: String,
    val studyMode: String,
    val notificationsEnabled: Boolean
)

// 2. DAO (Data Access Object - The Queries)
@Dao
interface StudentDao {
    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insertStudent(student: StudentEntity)

    // A Flow automatically emits updates whenever the database changes!
    @Query("SELECT * FROM students ORDER BY id DESC")
    fun getAllStudents(): Flow<List<StudentEntity>>

    @Query("DELETE FROM students")
    suspend fun deleteAll()
}

// 3. DATABASE (The Room Setup)
@Database(entities = [StudentEntity::class], version = 1, exportSchema = false)
abstract class StudentDatabase : RoomDatabase() {
    abstract fun studentDao(): StudentDao

    companion object {
        @Volatile
        private var INSTANCE: StudentDatabase? = null

        fun getDatabase(context: Context): StudentDatabase {
            return INSTANCE ?: synchronized(this) {
                val instance = Room.databaseBuilder(
                    context.applicationContext,
                    StudentDatabase::class.java,
                    "student_database"
                ).build()
                INSTANCE = instance
                instance
            }
        }
    }
}
